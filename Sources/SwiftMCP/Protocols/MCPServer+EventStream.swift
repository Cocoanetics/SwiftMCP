import Foundation

// MARK: - events/stream push delivery (modern only)
extension MCPServer {

    /// The principal a push stream is kept under, matching what
    /// `revokeEventSubscriptions(forPrincipal:)` looks for.
    private func eventStreamPrincipal() async -> String {
        let principal = await MCPTaskPrincipal.current().rawValue
        #if Server
        return Self.eventPrincipalDigest(principal)
        #else
        return principal
        #endif
    }

    /// Handles `events/stream`: a long-lived push subscription to one event.
    ///
    /// The stream sends `notifications/events/active` first, then replays the
    /// occurrences after the caller's cursor, then delivers live ones as `emit`
    /// records them, with `notifications/events/heartbeat` at the granted
    /// interval. When the server or provider closes it, it sends
    /// `notifications/events/terminated` and then the empty `EventsStreamResult`.
    /// A cancelled stream sends nothing more.
    ///
    /// - On Streamable HTTP the handler runs inside the request's own SSE stream
    ///   and returns only when the stream ends; a client disconnect cancels it.
    /// - Line transports (stdio, TCP, in-process) dispatch in order, so the
    ///   handler returns `nil` at once and the stream runs in its own task,
    ///   registered on the session so `notifications/cancelled` and teardown reach it.
    func handleEventsStream(_ request: JSONRPCMessage.JSONRPCRequestData) async -> JSONRPCMessage? {
        let runner: MCPEventStreamRunner
        let session: Session
        switch await acceptEventStream(request) {
        case .rejected(let response): return response
        case .accepted(let accepted, let current): (runner, session) = (accepted, current)
        }

        #if Server
        if let stream = Session.currentStreamContext, stream.kind == .request {
            return await runOnRequestStream(runner, streamID: stream.streamID, session: session)
        }
        #endif

        let task = MCPEventStreamTask()
        await session.registerEventStream(id: request.id) { task.cancel() }
        task.start {
            let outcome = await runner.run()
            await session.unregisterEventStream(id: request.id)
            if outcome != .cancelled {
                try? await runner.send(runner.finalResult)
            }
        }
        // A `notifications/cancelled` that reached this dispatch before the stream registered.
        if Task.isCancelled {
            await session.cancelInFlightRequest(id: request.id)
        }
        return nil
    }

    /// Validates an `events/stream` request and builds its stream, or the error to answer.
    private func acceptEventStream(_ request: JSONRPCMessage.JSONRPCRequestData) async -> EventStreamAcceptance {
        guard let provider = await eventsProvider(for: request) else {
            return .rejected(eventsError(request.id, -32601, "Method not found"))
        }
        guard await eventsCallerIsAuthenticated() else {
            return .rejected(eventsError(request.id, -32600, "Event streams require an authenticated caller"))
        }
        guard let params = try? request.params?.decoded(EventsStreamParams.self) else {
            return .rejected(eventsError(request.id, -32602, "Invalid params"))
        }
        if case .failure(let error) = await resolveEvent(
            params.name, arguments: params.arguments, mode: "push", provider: provider
        ) {
            return .rejected(JSONRPCMessage.errorResponse(id: request.id, error: error))
        }
        if let maxAgeMs = params.maxAgeMs, maxAgeMs < 0 {
            return .rejected(eventsError(request.id, -32602, "maxAgeMs must not be negative"))
        }
        if let heartbeatMs = params.heartbeatMs, heartbeatMs <= 0 {
            return .rejected(eventsError(request.id, -32602, "heartbeatMs must be positive"))
        }
        guard let session = Session.current else {
            return .rejected(eventsError(request.id, -32600, "Event streams need a connection to push on"))
        }

        let runner = MCPEventStreamRunner(
            id: request.id,
            params: params,
            principal: await eventStreamPrincipal(),
            log: provider.eventLog,
            registry: provider.eventStreamRegistry,
            configuration: provider.eventStreamConfiguration,
            send: { message in
                guard let transport = await session.transport else { throw CancellationError() }
                try await transport.send(message)
            }
        )
        return .accepted(runner, session)
    }

    #if Server
    /// Runs the stream inside the Streamable HTTP request stream it was opened on,
    /// returning the final result once it ends (`nil` when it was cancelled).
    private func runOnRequestStream(
        _ runner: MCPEventStreamRunner,
        streamID: UUID,
        session: Session
    ) async -> JSONRPCMessage? {
        let task = Task { await runner.run() }
        await session.registerEventStream(id: runner.id, streamID: streamID) { task.cancel() }
        let outcome = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        await session.unregisterEventStream(id: runner.id)
        return outcome == .cancelled ? nil : runner.finalResult
    }
    #endif
}

/// An accepted `events/stream` request, or the error it is answered with.
private enum EventStreamAcceptance {
    case rejected(JSONRPCMessage)
    case accepted(MCPEventStreamRunner, Session)
}

/// The task of a line-transport push stream, cancellable before it started.
final class MCPEventStreamTask: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<Void, Never>?
    private var cancelled = false

    func start(_ operation: @escaping @Sendable () async -> Void) {
        let task = Task { await operation() }
        let cancelNow = lock.withLock {
            self.task = task
            return cancelled
        }
        if cancelNow { task.cancel() }
    }

    func cancel() {
        let task = lock.withLock {
            cancelled = true
            return self.task
        }
        task?.cancel()
    }
}

/// How a push stream ended.
enum MCPEventStreamOutcome: Sendable, Equatable {
    /// Closed by the server: `terminated` was sent, the final result follows.
    case closed
    /// The log or the connection failed: `error` and `terminated` were sent, the final result follows.
    case failed
    /// Cancelled by the client or its disconnect: nothing more is sent.
    case cancelled
}

/// One `events/stream` push stream: replay from the log, then live occurrences
/// from the registry, interleaved with heartbeats.
struct MCPEventStreamRunner: Sendable {
    let id: JSONRPCID
    let params: EventsStreamParams
    let principal: String
    let log: any MCPEventLog
    let registry: MCPEventStreamRegistry
    let configuration: MCPEventStreamConfiguration
    let send: @Sendable (JSONRPCMessage) async throws -> Void

    private var heartbeat: TimeInterval {
        configuration.grantedHeartbeat(requestedMs: params.heartbeatMs)
    }

    /// The empty result that ends the stream.
    var finalResult: JSONRPCMessage {
        let result = EventsStreamResult(meta: meta)
        return JSONRPCMessage.response(id: id, result: .object((try? JSONDictionary(encoding: result)) ?? [:]))
    }

    private var meta: JSONDictionary {
        [MCPMetaKey.subscriptionId: id.jsonValue]
    }

    /// Runs the stream until it is closed, fails or is cancelled.
    func run() async -> MCPEventStreamOutcome {
        // Registered before the replay is read, so nothing emitted meanwhile is
        // missed; what both deliver is sent once.
        var subscription = await register()
        do {
            let replay = try await readReplay(after: params.cursor)
            try await sendActive(cursor: params.cursor ?? replay.cursor, truncated: replay.truncated)
            var position = try await deliver(replay)
            var replayed = Set(replay.records.map(\.occurrence.eventId))
            while true {
                let end = try await consume(subscription, from: &position, skipping: replayed)
                await registry.unregister(subscription.token)
                switch end {
                case .closed:
                    try? await sendNotification(
                        MCPEventsExtension.Notification.terminated,
                        EventsTerminatedNotificationParams(
                            error: JSONRPCError(code: -32000, message: "Event stream closed by the server"),
                            meta: meta
                        )
                    )
                    return .closed
                case nil:
                    return .cancelled
                case .overflow:
                    // The buffer overflowed: resume from the log and report the gap.
                    subscription = await register()
                    let recovery = try await readReplay(after: position)
                    try await sendActive(cursor: position, truncated: recovery.truncated)
                    position = try await deliver(recovery)
                    replayed = Set(recovery.records.map(\.occurrence.eventId))
                }
            }
        } catch {
            await registry.unregister(subscription.token)
            if Task.isCancelled { return .cancelled }
            let failure = JSONRPCError(code: -32603, message: "Event stream failed: \(error)")
            try? await sendNotification(
                MCPEventsExtension.Notification.error, EventsErrorNotificationParams(error: failure, meta: meta)
            )
            try? await sendNotification(
                MCPEventsExtension.Notification.terminated,
                EventsTerminatedNotificationParams(error: failure, meta: meta)
            )
            return .failed
        }
    }

    private func register() async -> MCPEventStreamSubscription {
        await registry.register(
            id: id, principal: principal, name: params.name, filter: params.arguments,
            capacity: configuration.bufferCapacity
        )
    }

    /// Occurrences read from the log, filtered, with the position after them.
    private struct Replay {
        var records: [MCPEventLogRecord] = []
        var cursor: String
        var truncated: Bool
    }

    /// Reads every retained occurrence after `cursor` that matches the filter.
    private func readReplay(after cursor: String?) async throws -> Replay {
        let maxAge = params.maxAgeMs.map { TimeInterval($0) / 1000 }
        func read(after cursor: String?) async throws -> MCPEventLogPage {
            try await log.read(name: params.name, after: cursor, maxAge: maxAge, limit: 100, now: Date())
        }
        var page = try await read(after: cursor)
        var replay = Replay(cursor: page.nextCursor, truncated: page.truncated)
        while true {
            replay.records += page.events.filter {
                MCPEventFilter.matches(params.arguments, attributes: $0.attributes)
            }
            replay.cursor = page.nextCursor
            guard page.hasMore else { return replay }
            page = try await read(after: page.nextCursor)
        }
    }

    /// Sends the replayed occurrences and returns the position after them.
    private func deliver(_ replay: Replay) async throws -> String {
        for record in replay.records {
            try await sendEvent(record)
        }
        return replay.cursor
    }

    /// Sends buffered occurrences and heartbeats until the registry ends the
    /// buffer (its reason) or the task is cancelled (`nil`).
    private func consume(
        _ subscription: MCPEventStreamSubscription,
        from position: inout String,
        skipping replayed: Set<String>
    ) async throws -> MCPEventStreamEnd? {
        var replayed = replayed
        let interval = heartbeat
        let configuration = configuration
        let registry = registry
        return try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                while true {
                    try await configuration.sleep(interval)
                    try Task.checkCancellation()
                    await registry.heartbeat(subscription.token)
                }
            }
            defer { group.cancelAll() }
            for await item in subscription.items {
                switch item {
                case .event(let record):
                    if replayed.remove(record.occurrence.eventId) != nil { continue }
                    try await sendEvent(record)
                    position = record.occurrence.cursor ?? position
                case .heartbeat(let cursor):
                    position = cursor ?? position
                    try await sendNotification(
                        MCPEventsExtension.Notification.heartbeat,
                        EventsHeartbeatNotificationParams(cursor: position, meta: meta)
                    )
                }
            }
            try Task.checkCancellation()
            return subscription.ending.reason
        }
    }

    private func sendActive(cursor: String, truncated: Bool) async throws {
        try await sendNotification(
            MCPEventsExtension.Notification.active,
            EventsActiveNotificationParams(
                cursor: cursor,
                truncated: truncated,
                heartbeatMs: Int((heartbeat * 1000).rounded()),
                meta: meta
            )
        )
    }

    private func sendEvent(_ record: MCPEventLogRecord) async throws {
        let occurrence = record.occurrence
        var tagged = occurrence.meta ?? [:]
        tagged.merge(meta) { _, new in new }
        try await sendNotification(
            MCPEventsExtension.Notification.event,
            EventsEventNotificationParams(
                eventId: occurrence.eventId, name: occurrence.name, timestamp: occurrence.timestamp,
                data: occurrence.data, cursor: occurrence.cursor, meta: tagged
            )
        )
    }

    private func sendNotification<Params: Encodable>(_ method: String, _ params: Params) async throws {
        try await send(.notification(method: method, params: .object(try JSONDictionary(encoding: params))))
    }
}
