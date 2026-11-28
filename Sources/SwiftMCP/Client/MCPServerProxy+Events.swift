#if Client
import Foundation

extension MCPServerProxy {
    /// Lists event types the server advertises (`events/list`).
    ///
    /// Events are a modern-era (`2026-07-28`) feature. Throws when the
    /// negotiated protocol era does not support them.
    public func listEvents(cursor: String? = nil) async throws -> EventsListResult {
        try requireEventsSupport()
        var params: JSONDictionary = [:]
        if let cursor {
            params["cursor"] = .string(cursor)
        }
        let result = try await requestResult(
            method: MCPEventsExtension.listMethod,
            params: params.isEmpty ? nil : params
        )
        recordEventHeaderParameters(from: result, replacing: cursor == nil)
        return try result.decoded(EventsListResult.self)
    }

    /// Polls one subscription once (`events/poll`).
    ///
    /// Pass the previous result's `cursor` back on the next poll; `nil` starts
    /// from now. Throws when the negotiated protocol era does not support Events.
    public func pollEvents(
        name: String,
        arguments: JSONValue = .object([:]),
        cursor: String? = nil,
        maxAgeMs: Int? = nil,
        maxEvents: Int? = nil
    ) async throws -> EventsPollResult {
        try requireEventsSupport()
        let params = try JSONDictionary(encoding: EventsPollParams(
            name: name,
            arguments: arguments,
            cursor: cursor,
            maxAgeMs: maxAgeMs,
            maxEvents: maxEvents
        ))
        return try await requestResult(
            method: MCPEventsExtension.pollMethod,
            params: params,
            as: EventsPollResult.self
        )
    }

    /// Polls one subscription repeatedly, yielding every result (each carries
    /// the `cursor` to persist).
    ///
    /// While a result has `hasMore` the next poll follows immediately; otherwise
    /// the loop waits `max(nextPollMs ?? 1000, minimumIntervalMs)` so a
    /// misbehaving server cannot induce a tight loop. The stream ends when its
    /// consumer stops iterating or the task is cancelled, and finishes with the
    /// error of a failed poll.
    ///
    /// - Parameters:
    ///   - cursor: The persisted cursor to resume from; `nil` starts from now.
    ///   - minimumIntervalMs: Floor between polls that are not draining a backlog.
    ///   - sleep: Waits the given milliseconds; injectable for tests.
    public nonisolated func pollEventsLoop(
        name: String,
        arguments: JSONValue = .object([:]),
        cursor: String? = nil,
        maxAgeMs: Int? = nil,
        maxEvents: Int? = nil,
        minimumIntervalMs: Int = 1000,
        sleep: @escaping @Sendable (_ milliseconds: Int) async throws -> Void = { milliseconds in
            try await Task.sleep(nanoseconds: UInt64(milliseconds) * 1_000_000)
        }
    ) -> AsyncThrowingStream<EventsPollResult, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                var cursor = cursor
                do {
                    while !Task.isCancelled {
                        let result = try await pollEvents(
                            name: name,
                            arguments: arguments,
                            cursor: cursor,
                            maxAgeMs: maxAgeMs,
                            maxEvents: maxEvents
                        )
                        cursor = result.cursor
                        continuation.yield(result)
                        if result.hasMore != true {
                            try await sleep(max(result.nextPollMs ?? 1000, minimumIntervalMs))
                        }
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: Task.isCancelled ? nil : error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Creates or refreshes a webhook subscription (`events/subscribe`).
    ///
    /// The caller must be authenticated (for example via ``meta`` `accessToken`);
    /// anonymous sessions are rejected by the server. Throws when the negotiated
    /// protocol era does not support Events.
    public func subscribeEvent(
        name: String,
        arguments: JSONValue = .object([:]),
        delivery: EventsWebhookDelivery,
        cursor: String? = nil,
        maxAgeMs: Int? = nil,
        ttlMs: Int? = nil
    ) async throws -> EventsSubscribeResult {
        try requireEventsSupport()
        let params = try JSONDictionary(encoding: EventsSubscribeParams(
            name: name,
            arguments: arguments,
            delivery: delivery,
            cursor: cursor,
            maxAgeMs: maxAgeMs,
            ttlMs: ttlMs
        ))
        return try await requestResult(
            method: MCPEventsExtension.subscribeMethod,
            params: params,
            as: EventsSubscribeResult.self
        )
    }

    /// Removes a webhook subscription (`events/unsubscribe`).
    ///
    /// Idempotent: an unknown or foreign key succeeds without effect. Throws when
    /// the negotiated protocol era does not support Events.
    public func unsubscribeEvent(
        name: String,
        arguments: JSONValue = .object([:]),
        delivery: EventsWebhookDelivery
    ) async throws {
        try requireEventsSupport()
        let params = try JSONDictionary(encoding: EventsUnsubscribeParams(
            name: name,
            arguments: arguments,
            delivery: delivery
        ))
        _ = try await requestResult(
            method: MCPEventsExtension.unsubscribeMethod,
            params: params,
            as: EventsUnsubscribeResult.self
        )
    }

    /// Events require a negotiated modern revision whose profile includes
    /// ``MCPFeature/events``. Legacy connections fail here before a request is sent.
    private func requireEventsSupport() throws {
        guard negotiatedEra == .modern,
              let version = modernProtocolVersion,
              MCPProtocolVersion.profile(for: version)?.has(.events) == true else {
            throw MCPServerProxyError.communicationError(
                "Events require a negotiated modern protocol revision that supports them"
            )
        }
    }
}
#endif
