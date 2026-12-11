#if Server
import Foundation

// Decoupled-mode dispatch for `StdioTransport`: what `serveReadLoop` does with
// each payload it read, and how it settles requests still in flight at the end.
extension StdioTransport {
    /// Decodes one stdin payload and dispatches it — on the read loop, or as a
    /// tracked task once the handshake allows concurrent dispatch.
    func routeInbound(_ data: Data, handshake: inout StdioHandshake) async {
        guard let dispatcher else {
            logger.error("Received stdio data before a dispatcher was connected")
            return
        }
        let messages: [JSONRPCMessage]
        do {
            messages = try JSONRPCMessage.decodeMessages(from: data)
        } catch {
            logger.error("Error handling stdio message: \(error)")
            return
        }
        guard case .concurrentAfterInitialization = dispatchPolicy else {
            await dispatch(messages, through: dispatcher)
            return
        }
        if handshake.dispatchesConcurrently(messages) {
            // The spawned task inherits `Session.current`, so its reply and any
            // mid-call notifications route back over this transport.
            inFlightRequests.spawn { [self] in
                await dispatch(messages, through: dispatcher)
            }
        } else {
            let replies = await dispatch(messages, through: dispatcher)
            handshake.observe(messages, replies: replies)
        }
    }

    /// Routes decoded messages through the dispatcher and writes any replies to
    /// stdout, returning them.
    @discardableResult
    func dispatch(
        _ messages: [JSONRPCMessage],
        through dispatcher: any MCPDispatcher
    ) async -> [JSONRPCMessage] {
        let replies: [JSONRPCMessage]
        if messages.count == 1 {
            if let reply = await dispatcher.handle(messages[0]) {
                replies = [reply]
            } else {
                replies = []
            }
        } else {
            replies = await dispatcher.handle(messages)
        }
        guard !replies.isEmpty else { return replies }
        do {
            try await send(replies)
        } catch {
            logger.error("Error handling stdio message: \(error)")
        }
        return replies
    }

    /// Settles the requests still in flight once the read loop ended: after EOF
    /// they get the policy's drain timeout to reply; after `stop()` (or once
    /// that timeout passed) everything left is cancelled and given a bounded
    /// grace to return.
    func settleInFlightRequests(session: Session) async {
        guard case .concurrentAfterInitialization(let eofDrainTimeout) = dispatchPolicy else {
            return
        }
        let stopped = inFlightRequests.isClosed
        if !stopped, await inFlightRequests.drain(timeout: eofDrainTimeout) {
            return
        }
        inFlightRequests.close()
        guard inFlightRequests.count > 0 else { return }
        logger.warning("Cancelling \(inFlightRequests.count) stdio request(s) still in flight")
        // Nobody reads stdout replies any more: cancel the remaining requests,
        // suppress their replies, and fail their server→client requests
        // (`sampling`, `elicitation`, `roots`), whose waits cancellation alone
        // does not end — no reply to them can arrive once stdin is gone.
        await session.disconnectRequests()
        await session.cancelAllWaitingTasks()
        if !(await inFlightRequests.drain(timeout: cancellationGrace)) {
            logger.error("\(inFlightRequests.count) stdio request(s) did not return after cancellation")
        }
    }
}
#endif
