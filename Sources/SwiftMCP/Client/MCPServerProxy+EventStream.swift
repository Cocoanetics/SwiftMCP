#if Client
import Foundation

/// The long-lived `events/stream` push subscription.
///
/// Each attempt is one `events/stream` request with an id the proxy allocates;
/// the server echoes it as `_meta["io.modelcontextprotocol/subscriptionId"]` on
/// every stream notification, and ``eventStreamRoutes`` sends those to the
/// attempt instead of the global handler table.
extension MCPServerProxy {
    /// Opens an `events/stream` subscription and yields its notifications.
    ///
    /// The sequence remembers the last cursor seen on `active`, `event` and
    /// `heartbeat`. When the stream drops, or nothing arrives for
    /// ``MCPEventStreamReconnect/heartbeatTimeoutFactor`` × the granted
    /// `heartbeatMs`, it re-opens from that cursor with exponential backoff
    /// (unless `reconnect` is ``MCPEventStreamReconnect/disabled``, in which case
    /// it throws). It finishes normally on the server's final result or after
    /// ``EventStreamElement/terminated(reason:)``, and throws when the server
    /// rejects the request. `notifications/events/error` is yielded as
    /// ``EventStreamElement/error(_:)`` and the stream stays open.
    ///
    /// Cancelling the consuming task (or dropping the sequence) ends the request:
    /// over HTTP the POST is aborted; on stdio and TCP `notifications/cancelled`
    /// is sent for it.
    ///
    /// - Parameters:
    ///   - cursor: The persisted cursor to resume from; `nil` starts from now.
    ///   - maxAgeMs: Replay floor in milliseconds.
    ///   - heartbeatMs: Suggested heartbeat interval; the server's grant wins.
    ///   - reconnect: Reconnect policy, with injectable waits for tests.
    public nonisolated func streamEvents(
        name: String,
        arguments: JSONValue = .object([:]),
        cursor: String? = nil,
        maxAgeMs: Int? = nil,
        heartbeatMs: Int? = nil,
        reconnect: MCPEventStreamReconnect = .default
    ) -> AsyncThrowingStream<EventStreamElement, Error> {
        let (stream, continuation) = AsyncThrowingStream<EventStreamElement, Error>.makeStream()
        let params = EventsStreamParams(
            name: name,
            arguments: arguments,
            cursor: cursor,
            maxAgeMs: maxAgeMs,
            heartbeatMs: heartbeatMs
        )
        let task = Task {
            await self.runEventStream(params, reconnect: reconnect, continuation: continuation)
        }
        continuation.onTermination = { _ in
            task.cancel()
        }
        return stream
    }

    /// Hands a `notifications/events/*` to the attempt whose request id it
    /// echoes. Returns `false` for any other notification.
    internal func routeEventStreamNotification(_ notification: JSONRPCMessage.JSONRPCNotificationData) -> Bool {
        guard notification.method.hasPrefix(Self.eventNotificationPrefix) else {
            return false
        }
        let rawID = notification.params?["_meta"]?[MCPMetaKey.subscriptionId]
        if let key = rawID?.stringValue ?? rawID?.intValue.map(String.init),
           let route = eventStreamRoutes[key] {
            route.yield(.notification(notification))
        } else {
            let subscription = String(describing: rawID)
            logger.trace("[MCP DEBUG] Dropping \(notification.method) for unknown subscription \(subscription)")
        }
        return true
    }

    private static let eventNotificationPrefix = "notifications/events/"

    // MARK: - Driver

    private func runEventStream(
        _ params: EventsStreamParams,
        reconnect: MCPEventStreamReconnect,
        continuation: AsyncThrowingStream<EventStreamElement, Error>.Continuation
    ) async {
        do {
            try requireEventsSupport()
        } catch {
            continuation.finish(throwing: error)
            return
        }
        var position = EventStreamPosition(cursor: params.cursor)
        var failures = 0
        while true {
            let outcome = await runEventStreamAttempt(
                params,
                position: &position,
                reconnect: reconnect,
                continuation: continuation
            )
            switch outcome {
            case .finished:
                continuation.finish()
                return
            case .failed(let error):
                continuation.finish(throwing: error)
                return
            case .dropped(let error, let receivedMessages):
                guard reconnect.isEnabled else {
                    continuation.finish(throwing: error)
                    return
                }
                failures = receivedMessages ? 1 : failures + 1
                let delay = reconnect.delay(beforeAttempt: failures)
                logger.info("[MCP] events/stream dropped: \(error.localizedDescription); re-opening in \(delay) ms")
                do {
                    try await reconnect.sleep(delay)
                } catch {
                    continuation.finish()
                    return
                }
                if Task.isCancelled || isDisconnecting {
                    continuation.finish()
                    return
                }
            }
        }
    }

    /// Runs one `events/stream` request until it ends, is cancelled, or the
    /// watchdog gives up on it.
    private func runEventStreamAttempt(
        _ params: EventsStreamParams,
        position: inout EventStreamPosition,
        reconnect: MCPEventStreamReconnect,
        continuation: AsyncThrowingStream<EventStreamElement, Error>.Continuation
    ) async -> EventStreamAttemptOutcome {
        let requestID = JSONRPCID.string("events-stream-\(nextRequestID().stringValue)")
        let request: JSONRPCMessage
        do {
            request = try Self.eventStreamRequest(params, id: requestID, cursor: position.cursor)
        } catch {
            return .failed(error)
        }
        let (inbox, input) = AsyncStream<EventStreamInboxItem>.makeStream()
        let route = requestID.stringValue
        eventStreamRoutes[route] = input
        let sender = startEventStreamRequest(request, reportingTo: input)
        var watchdog = EventStreamWatchdog(inbox: input, sleep: reconnect.watchdogSleep)
        defer {
            sender.cancel()
            watchdog.cancel()
            input.finish()
            eventStreamRoutes[route] = nil
        }
        // The watchdog stays idle until this attempt's `active` grants an interval.
        position.heartbeatMs = nil
        var receivedMessages = false
        for await item in inbox {
            switch item {
            case .notification(let notification):
                receivedMessages = true
                let element = eventStreamElement(from: notification)
                if let element {
                    position.advance(with: element)
                    continuation.yield(element)
                }
                if case .terminated = element {
                    return .finished
                }
                watchdog.arm(heartbeatMs: position.heartbeatMs)
            case .watchdogExpired(let generation):
                guard generation == watchdog.generation else { continue }
                await cancelLineEventStream(requestID, reason: "No message within the heartbeat timeout")
                let silence = MCPEventStreamReconnect.timeout(heartbeatMs: position.heartbeatMs ?? 0)
                let error = MCPServerProxyError.communicationError("events/stream sent nothing for \(silence) ms")
                return .dropped(error, receivedMessages: receivedMessages)
            case .completed(let result):
                return await eventStreamOutcome(result, requestID: requestID, receivedMessages: receivedMessages)
            }
        }
        // The inbox ends early only when the consuming task was cancelled.
        await cancelLineEventStream(requestID, reason: "Client cancelled the event stream")
        return .finished
    }

    private func eventStreamOutcome(
        _ result: Result<JSONRPCMessage, Error>,
        requestID: JSONRPCID,
        receivedMessages: Bool
    ) async -> EventStreamAttemptOutcome {
        switch result {
        case .success(.errorResponse(let response)):
            return .failed(typedModernError(response.error)
                ?? MCPServerProxyError.communicationError(response.error.message))
        case .success:
            // The final (empty) `EventsStreamResult`.
            return .finished
        case .failure(let error):
            if Task.isCancelled || isDisconnecting {
                await cancelLineEventStream(requestID, reason: "Client cancelled the event stream")
                return .finished
            }
            guard isRetryableEventStreamFailure(error) else {
                return .failed(error)
            }
            return .dropped(error, receivedMessages: receivedMessages)
        }
    }

    /// Transport-level failures are worth re-opening for; protocol, auth and
    /// connection-gone failures would only fail again.
    private func isRetryableEventStreamFailure(_ error: Error) -> Bool {
        switch error {
        case MCPServerProxyError.httpStatus(let status, _):
            return status >= 500 || status == 408 || status == 429
        case MCPServerProxyError.communicationError:
            guard streamFailure == nil else { return false }
            if case .sse = config {
                return true
            }
            return lineTransport != nil
        case is URLError:
            return true
        default:
            return false
        }
    }

    private static func eventStreamRequest(
        _ params: EventsStreamParams,
        id: JSONRPCID,
        cursor: String?
    ) throws -> JSONRPCMessage {
        let attemptParams = EventsStreamParams(
            name: params.name,
            arguments: params.arguments,
            cursor: cursor,
            maxAgeMs: params.maxAgeMs,
            heartbeatMs: params.heartbeatMs
        )
        return .request(
            id: id,
            method: MCPEventsExtension.streamMethod,
            params: .object(try JSONDictionary(encoding: attemptParams))
        )
    }

    private func eventStreamElement(from notification: JSONRPCMessage.JSONRPCNotificationData) -> EventStreamElement? {
        let params = notification.params ?? .object([:])
        do {
            switch notification.method {
            case MCPEventsExtension.Notification.active:
                let active = try params.decoded(EventsActiveNotificationParams.self)
                return .active(
                    cursor: active.cursor,
                    truncated: active.truncated ?? false,
                    heartbeatMs: active.heartbeatMs
                )
            case MCPEventsExtension.Notification.event:
                return .event(try params.decoded(EventsEventNotificationParams.self))
            case MCPEventsExtension.Notification.heartbeat:
                return .heartbeat(cursor: try params.decoded(EventsHeartbeatNotificationParams.self).cursor)
            case MCPEventsExtension.Notification.error:
                return .error(try params.decoded(EventsErrorNotificationParams.self).error)
            case MCPEventsExtension.Notification.terminated:
                return .terminated(reason: try params.decoded(EventsTerminatedNotificationParams.self).error)
            default:
                logger.trace("[MCP DEBUG] Ignoring unknown event stream notification \(notification.method)")
                return nil
            }
        } catch {
            logger.error("[MCP] Failed to decode \(notification.method): \(String(describing: error))")
            return nil
        }
    }
}
#endif
