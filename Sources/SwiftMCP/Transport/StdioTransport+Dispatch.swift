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
    /// that timeout passed) everything left is abandoned and given a bounded
    /// grace to return.
    func settleInFlightRequests() async {
        guard case .concurrentAfterInitialization(let eofDrainTimeout) = dispatchPolicy else {
            return
        }
        if !inFlightRequests.isClosed, await inFlightRequests.drain(timeout: eofDrainTimeout) {
            return
        }
        if inFlightRequests.count > 0 {
            logger.warning("Cancelling \(inFlightRequests.count) stdio request(s) still in flight")
        }
        await abandonInFlightRequests()
        if !(await inFlightRequests.drain(timeout: cancellationGrace)) {
            logger.error("\(inFlightRequests.count) stdio request(s) did not return after cancellation")
        }
    }

    /// Refuses new requests, then cancels the ones in flight.
    ///
    /// The session is disconnected *before* any task is cancelled, so a request
    /// that turns its cancellation into an error reply finds itself cancelled
    /// and suppresses that reply. Its server→client requests (`sampling`,
    /// `elicitation`, `roots`) are failed too: task cancellation alone does not
    /// end those waits, and no answer to them is coming. Idempotent.
    func abandonInFlightRequests() async {
        if let session = inFlightRequests.closeAdmission() {
            await session.disconnectRequests()
            await session.cancelAllWaitingTasks()
        }
        inFlightRequests.cancelAll()
    }
}
#endif
