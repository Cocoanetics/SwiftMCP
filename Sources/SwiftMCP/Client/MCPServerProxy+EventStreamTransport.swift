#if Client
import Foundation

/// What reaches one `events/stream` attempt, in arrival order.
internal enum EventStreamInboxItem: Sendable {
    /// A `notifications/events/*` routed here by its subscription id.
    case notification(JSONRPCMessage.JSONRPCNotificationData)
    /// The request ended: its final response, or the failure that ended it.
    case completed(Result<JSONRPCMessage, Error>)
    /// A liveness window passed without a message.
    case watchdogExpired(generation: Int)
}

/// Sending, answering and cancelling the `events/stream` requests the proxy
/// numbers itself (see ``ProxyNumberedLineTransport``).
extension MCPServerProxy {
    /// Delivers a line-transport response to a request the proxy numbered itself.
    internal func resolveProxyNumberedResponse(_ message: JSONRPCMessage) {
        guard let id = message.id, responses.resolve(id, with: message) else {
            logger.trace("[MCP DEBUG] Dropping response for unknown request \(message.id?.stringValue ?? "nil")")
            return
        }
    }

    /// Sends `request` in a task that posts its outcome to `inbox`; cancelling
    /// the task abandons the request.
    internal func startEventStreamRequest(
        _ request: JSONRPCMessage,
        reportingTo inbox: AsyncStream<EventStreamInboxItem>.Continuation
    ) -> Task<Void, Never> {
        Task {
            let result: Result<JSONRPCMessage, Error>
            do {
                result = .success(try await self.sendEventStreamRequest(request))
            } catch {
                result = .failure(error)
            }
            inbox.yield(.completed(result))
        }
    }

    /// Sends an `events/stream` request and waits for its final response. Over
    /// HTTP this is a normal streamable request (cancelling it aborts the POST);
    /// on a line transport the request keeps the proxy's id, see
    /// ``ProxyNumberedLineTransport``.
    private func sendEventStreamRequest(_ request: JSONRPCMessage) async throws -> JSONRPCMessage {
        if case .sse = config {
            return try await send(request)
        }
        guard let lineTransport, let requestID = request.id else {
            throw MCPServerProxyError.communicationError("Not connected to line-based server")
        }
        let message = injectingModernMeta(into: request)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                // The inbound stream already ended and failed every pending
                // response, so nothing would ever answer this one.
                if let endError = (lineTransport as? ProxyNumberedLineTransport)?.inboundEndError {
                    continuation.resume(throwing: endError)
                    return
                }
                responses.register(requestID, continuation)
                do {
                    try lineTransport.send(message)
                } catch {
                    _ = responses.fail(requestID, with: error)
                }
            }
        } onCancel: {
            Task { await self.failProxyNumberedRequest(requestID) }
        }
    }

    private func failProxyNumberedRequest(_ requestID: JSONRPCID) {
        _ = responses.fail(requestID, with: CancellationError())
    }

    /// Tells a line-transport server to stop an abandoned `events/stream`
    /// request. HTTP needs nothing: dropping the POST is the cancellation.
    internal func cancelLineEventStream(_ requestID: JSONRPCID, reason: String) async {
        if case .sse = config {
            return
        }
        let requestIDValue: JSONValue
        switch requestID {
        case .integer(let value): requestIDValue = .integer(value)
        case .string(let value): requestIDValue = .string(value)
        }
        let notification = JSONRPCMessage.notification(
            method: "notifications/cancelled",
            params: .object(["requestId": requestIDValue, "reason": .string(reason)])
        )
        do {
            try await sendNotification(notification)
        } catch {
            logger.debug("[MCP DEBUG] Could not cancel events/stream \(requestID.stringValue): \(error)")
        }
    }
}

/// The resume position an `events/stream` sequence carries across attempts.
internal struct EventStreamPosition {
    var cursor: String?
    var heartbeatMs: Int?

    mutating func advance(with element: EventStreamElement) {
        switch element {
        case .active(let cursor, _, let heartbeatMs):
            if let cursor {
                self.cursor = cursor
            }
            // Only the current attempt's grant counts; none means no watchdog.
            self.heartbeatMs = heartbeatMs
        case .event(let occurrence):
            if let cursor = occurrence.cursor {
                self.cursor = cursor
            }
        case .heartbeat(let cursor):
            if let cursor {
                self.cursor = cursor
            }
        case .error, .terminated:
            break
        }
    }
}

internal enum EventStreamAttemptOutcome {
    /// The sequence ends normally.
    case finished
    /// The sequence throws `error`.
    case failed(Error)
    /// The stream broke; re-open it if the policy allows.
    case dropped(Error, receivedMessages: Bool)
}

/// Posts ``EventStreamInboxItem/watchdogExpired(generation:)`` once a liveness
/// window passes; every ``arm(heartbeatMs:)`` restarts the window.
internal struct EventStreamWatchdog {
    let inbox: AsyncStream<EventStreamInboxItem>.Continuation
    let sleep: @Sendable (_ milliseconds: Int) async throws -> Void
    private(set) var generation = 0
    private var task: Task<Void, Never>?

    init(inbox: AsyncStream<EventStreamInboxItem>.Continuation, sleep: @escaping @Sendable (Int) async throws -> Void) {
        self.inbox = inbox
        self.sleep = sleep
    }

    /// Restarts the window for `heartbeatMs`; `nil` (no interval known yet)
    /// leaves the watchdog idle.
    mutating func arm(heartbeatMs: Int?) {
        task?.cancel()
        task = nil
        generation += 1
        guard let heartbeatMs else { return }
        let timeout = MCPEventStreamReconnect.timeout(heartbeatMs: heartbeatMs)
        let generation = self.generation
        let inbox = self.inbox
        let sleep = self.sleep
        task = Task {
            do {
                try await sleep(timeout)
                inbox.yield(.watchdogExpired(generation: generation))
            } catch {
                // Re-armed or cancelled.
            }
        }
    }

    func cancel() {
        task?.cancel()
    }
}
#endif
