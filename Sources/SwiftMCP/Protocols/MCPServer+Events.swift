import Foundation

// MARK: - events/list (MCP Events)
extension MCPServer {

    /// Whether this server declares at least one event.
    internal func serverDeclaresEvents() async -> Bool {
        guard let provider = self as? MCPEventProviding else { return false }
        return !(await provider.mcpEventMetadata).isEmpty
    }

    /// Handles `events/list` on modern requests and opted-in legacy sessions.
    internal func handleEventsList(_ request: JSONRPCMessage.JSONRPCRequestData) async -> JSONRPCMessage {
        guard await supportsEventsMethod(request.method) else {
            return JSONRPCMessage.errorResponse(
                id: request.id,
                error: .init(code: -32601, message: "Method not found")
            )
        }

        let metadata = await (self as? MCPEventProviding)?.mcpEventMetadata ?? []
        let result = EventsListResult(events: metadata.map(\.descriptor))
        do {
            return JSONRPCMessage.response(id: request.id, result: .object(try JSONDictionary(encoding: result)))
        } catch {
            return JSONRPCMessage.errorResponse(
                id: request.id,
                error: .init(code: -32603, message: "Internal error: \(error.localizedDescription)")
            )
        }
    }
}

// MARK: - Shared checks and events/poll (modern only)
extension MCPServer {

    internal func eventsError(_ id: JSONRPCID?, _ code: Int, _ message: String) -> JSONRPCMessage {
        JSONRPCMessage.errorResponse(id: id, error: .init(code: code, message: message))
    }

    /// Session-negotiated identity wins over conflicting per-request metadata.
    /// Legacy compatibility covers only discovery and webhook subscriptions;
    /// poll and stream always require the modern Events profile.
    internal func supportsEventsMethod(_ method: String) async -> Bool {
        if let profile = await RequestContext.current?.modernProfile, profile.has(.events) {
            return true
        }
        guard allowsLegacyEvents,
              let version = await Session.current?.negotiatedProtocolVersion,
              MCPProtocolVersion.legacySupported.contains(version) else { return false }
        switch method {
        case MCPEventsExtension.listMethod, MCPEventsExtension.subscribeMethod, MCPEventsExtension.unsubscribeMethod:
            return true
        default:
            return false
        }
    }

    /// Resolves the provider when this method is available for the request's era.
    internal func eventsProvider(for request: JSONRPCMessage.JSONRPCRequestData) async -> (any MCPEventProviding)? {
        guard await supportsEventsMethod(request.method),
              let provider = self as? MCPEventProviding,
              await serverDeclaresEvents() else { return nil }
        return provider
    }

    /// Event delivery requires a user or token principal. A stable legacy
    /// session ID is a task ownership key, but does not authenticate a caller.
    internal func eventsCallerIsAuthenticated() async -> Bool {
        let principal = await MCPTaskPrincipal.current().rawValue
        return principal.hasPrefix("user:") || principal.hasPrefix("token:")
    }

    /// The delivery-mode gate of subscribe, poll and stream: `-32026` Unsupported
    /// when `event` restricts its modes and `mode` is not one of them. An event
    /// without a `delivery` list offers every mode.
    internal func validateDeliveryMode(_ mode: String, event: MCPEventMetadata) -> JSONRPCError? {
        guard let modes = event.delivery, !modes.contains(mode) else { return nil }
        return Self.unsupportedDeliveryMode(mode)
    }

    fileprivate static func unsupportedDeliveryMode(_ mode: String) -> JSONRPCError {
        JSONRPCError(
            code: -32026,
            message: "Unsupported",
            data: .object(["feature": .string("deliveryMode"), "value": .string(mode)])
        )
    }

    /// Resolves the event `name` and checks `mode` and the filter `arguments`.
    internal func resolveEvent(
        _ name: String,
        arguments: JSONValue,
        mode: String,
        provider: any MCPEventProviding
    ) async -> Result<MCPEventMetadata, JSONRPCError> {
        guard let event = await provider.mcpEventMetadata.first(where: { $0.name == name }) else {
            return .failure(JSONRPCError(code: -32602, message: "Unknown event: \(name)"))
        }
        if let unsupported = validateDeliveryMode(mode, event: event) {
            return .failure(unsupported)
        }
        do {
            try EventFilterValidator.validate(arguments, against: event.descriptor.inputSchema)
        } catch {
            return .failure(JSONRPCError(code: -32602, message: "Invalid filter: \(error)"))
        }
        return .success(event)
    }

    /// Handles `events/poll`: reads the occurrences after the caller's cursor
    /// from ``MCPEventProviding/eventLog``, filtered by its arguments. Stateless;
    /// no subscription is recorded.
    internal func handleEventsPoll(
        _ request: JSONRPCMessage.JSONRPCRequestData,
        now: Date = Date()
    ) async -> JSONRPCMessage {
        guard let provider = await eventsProvider(for: request) else {
            return eventsError(request.id, -32601, "Method not found")
        }
        guard await eventsCallerIsAuthenticated() else {
            return eventsError(request.id, -32600, "Event polling requires an authenticated caller")
        }
        guard let params = try? request.params?.decoded(EventsPollParams.self) else {
            return eventsError(request.id, -32602, "Invalid params")
        }
        let event: MCPEventMetadata
        switch await resolveEvent(
            params.name, arguments: params.arguments, mode: "poll", provider: provider
        ) {
        case .failure(let error): return JSONRPCMessage.errorResponse(id: request.id, error: error)
        case .success(let resolved): event = resolved
        }
        if let maxEvents = params.maxEvents, maxEvents <= 0 {
            return eventsError(request.id, -32602, "maxEvents must be positive")
        }
        if let maxAgeMs = params.maxAgeMs, maxAgeMs < 0 {
            return eventsError(request.id, -32602, "maxAgeMs must not be negative")
        }

        do {
            let result = try await readPoll(
                params, provider: provider, schema: event.descriptor.payloadSchema, now: now
            )
            return JSONRPCMessage.response(id: request.id, result: .object(try JSONDictionary(encoding: result)))
        } catch {
            return eventsError(request.id, -32603, "Internal error: \(error.localizedDescription)")
        }
    }

    /// Reads one poll result from the provider's log: up to the server's cap of
    /// occurrences matching the filter, after the caller's cursor.
    fileprivate func readPoll(
        _ params: EventsPollParams,
        provider: any MCPEventProviding,
        schema: JSONSchema?,
        now: Date
    ) async throws -> EventsPollResult {
        let serverMax = max(1, provider.eventPollMaxEvents)
        let limit = min(params.maxEvents ?? serverMax, serverMax)
        let maxAge = params.maxAgeMs.map { TimeInterval($0) / 1000 }
        let log = provider.eventLog
        func matching(_ page: MCPEventLogPage) throws -> [MCPEventOccurrence] {
            try page.events.filter { type(of: provider).filter(params.arguments, matches: $0.attributes) }.map {
                // Poll carries the position on the result, not on each occurrence.
                MCPEventOccurrence(
                    eventId: $0.occurrence.eventId, name: $0.occurrence.name,
                    timestamp: $0.occurrence.timestamp,
                    data: try MCPEventPayload.normalizeAndValidate($0.occurrence.data, against: schema),
                    meta: $0.occurrence.meta
                )
            }
        }

        var page = try await log.read(
            name: params.name, after: params.cursor, maxAge: maxAge, limit: limit, now: now
        )
        let truncated = page.truncated
        var events = try matching(page)
        // Occurrences the filter drops do not count against the cap.
        while page.hasMore, events.count < limit {
            page = try await log.read(
                name: params.name, after: page.nextCursor, maxAge: maxAge, limit: limit - events.count, now: now
            )
            events += try matching(page)
        }
        return EventsPollResult(
            events: events,
            cursor: page.nextCursor,
            truncated: truncated,
            hasMore: page.hasMore,
            nextPollMs: max(0, Int((provider.eventPollInterval * 1000).rounded()))
        )
    }

    /// Routes the `events/*` methods; `nil` when `request` is not one of them.
    /// `events/stream` is answered later (or never) and is routed by `handleRequest`.
    internal func dispatchEventsRequest(_ request: JSONRPCMessage.JSONRPCRequestData) async -> JSONRPCMessage? {
        switch request.method {
        case MCPEventsExtension.listMethod: return await handleEventsList(request)
        case MCPEventsExtension.subscribeMethod: return await handleEventsSubscribe(request)
        case MCPEventsExtension.unsubscribeMethod: return await handleEventsUnsubscribe(request)
        case MCPEventsExtension.pollMethod: return await handleEventsPoll(request)
        default: return nil
        }
    }
}

#if Server
import Crypto

// MARK: - events/subscribe and events/unsubscribe (webhook delivery)
extension MCPServer {

    /// Stable digest under which a principal is stored, so a bearer token never
    /// reaches the store or its file.
    public static func eventPrincipalDigest(_ principal: String) -> String {
        "sha256:" + SHA256.hash(data: Data(principal.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Revocation hook: drops every webhook subscription owned by `principal`
    /// (for example after its token was revoked) and returns the removed records.
    /// The principal's live `events/stream` push streams are terminated too.
    @discardableResult
    public func revokeEventSubscriptions(forPrincipal principal: String) async throws -> [MCPEventSubscription] {
        guard let provider = self as? MCPEventProviding else { return [] }
        let digest = Self.eventPrincipalDigest(principal)
        await provider.eventStreamRegistry.close(principal: digest)
        return try await provider.eventSubscriptionStore.revoke(principal: digest)
    }

    /// The caller's stored principal, or `nil` when the request is unauthenticated.
    /// An anonymous caller has no identity to bind a subscription to, and the
    /// compound key is guessable, so it could remove or overwrite another's.
    private func eventsPrincipal() async -> String? {
        guard await eventsCallerIsAuthenticated() else { return nil }
        return Self.eventPrincipalDigest(await MCPTaskPrincipal.current().rawValue)
    }

    /// Wire delivery status reported on subscribe refresh.
    private static func deliveryStatus(of subscription: MCPEventSubscription) -> EventsSubscribeResult.DeliveryStatus {
        let formatter = ISO8601DateFormatter()
        return .init(
            active: subscription.isDeliveryActive,
            lastDeliveryAt: subscription.lastDeliveryAt.map(formatter.string(from:)),
            lastError: subscription.lastDeliveryError,
            failedSince: subscription.failedSince.map(formatter.string(from:))
        )
    }

    /// Why `params` is not an acceptable subscription, or `nil` if it is.
    private func validateSubscribe(
        _ params: EventsSubscribeParams,
        provider: any MCPEventProviding
    ) async -> JSONRPCError? {
        // `events/subscribe` only creates webhook subscriptions.
        let mode = params.delivery.mode ?? "webhook"
        guard mode == "webhook" else { return Self.unsupportedDeliveryMode(mode) }
        if case .failure(let error) = await resolveEvent(
            params.name, arguments: params.arguments, mode: mode, provider: provider
        ) {
            return error
        }
        do {
            try provider.eventDeliveryConfiguration.urlPolicy.validate(params.delivery.url)
        } catch {
            return JSONRPCError(code: -32602, message: "Invalid webhook URL: \(error)")
        }
        guard let secret = params.delivery.secret, (try? WebhookSigner(secret: secret)) != nil else {
            return JSONRPCError(code: -32602, message: "Invalid or missing webhook secret")
        }
        return nil
    }

    /// Handles `events/subscribe`: creates or refreshes the caller's webhook
    /// subscription.
    ///
    /// Events published through ``MCPEventProviding/emit(_:_:eventId:attributes:)``
    /// are signed and delivered to matching active webhook subscriptions by
    /// `MCPEventDeliveryEngine`.
    ///
    /// Before anything is stored, the callback is verified: a signed
    /// `{"type":"verification","challenge":…}` POST (fresh `webhook-id`,
    /// `webhook-timestamp`, `webhook-signature` and `X-MCP-Subscription-Id`)
    /// goes to the URL through the delivery URL policy and transport, once and
    /// without following redirects, and must be answered 2xx with the challenge
    /// echoed. The subscription is only stored after that succeeds, so an
    /// unverified subscription never exists and never receives deliveries. A
    /// refresh keeps the existing subscription's id in the challenge. Subscribes
    /// for one key are serialized from lookup to store, so the challenged id is
    /// the stored one, and the lifetime is granted from when verification
    /// finished.
    ///
    /// A successful verification is cached per (principal, callback URL) for
    /// ``MCPEventDeliveryConfiguration/verificationCacheTTL``, so refreshes skip
    /// the challenge. A failure stores nothing and answers `-32015`
    /// CallbackEndpointError with `data.reason` `challenge_failed`, `timeout` or
    /// `unreachable`.
    internal func handleEventsSubscribe(
        _ request: JSONRPCMessage.JSONRPCRequestData,
        now: Date = Date()
    ) async -> JSONRPCMessage {
        guard let provider = await eventsProvider(for: request) else {
            return eventsError(request.id, -32601, "Method not found")
        }
        guard let principal = await eventsPrincipal() else {
            return eventsError(request.id, -32600, "Event subscriptions require an authenticated caller")
        }
        guard let params = try? request.params?.decoded(EventsSubscribeParams.self) else {
            return eventsError(request.id, -32602, "Invalid params")
        }
        if let problem = await validateSubscribe(params, provider: provider) {
            return JSONRPCMessage.errorResponse(id: request.id, error: problem)
        }
        guard let secret = params.delivery.secret else {
            return eventsError(request.id, -32602, "Invalid or missing webhook secret")
        }

        let maxTTL = provider.eventSubscriptionMaxTTL
        var ttl = maxTTL
        if let ttlMs = params.ttlMs {
            guard ttlMs > 0 else { return eventsError(request.id, -32602, "ttlMs must be positive") }
            ttl = min(maxTTL, Double(ttlMs) / 1000)
        }
        let expiresAt = now.addingTimeInterval(ttl)

        let subscription = MCPEventSubscription(
            principal: principal,
            name: params.name,
            arguments: params.arguments,
            url: params.delivery.url,
            secret: secret,
            createdAt: now,
            expiresAt: expiresAt,
            cursor: params.cursor
        )
        do {
            let stored: MCPEventUpsertResult
            switch try await storeVerifiedSubscription(subscription, provider: provider, now: now) {
            case .failure(let failure):
                return JSONRPCMessage.errorResponse(id: request.id, error: Self.callbackEndpointError(failure))
            case .success(let result): stored = result
            }
            let result = EventsSubscribeResult(
                id: stored.subscription.id,
                refreshBefore: ISO8601DateFormatter().string(from: stored.subscription.expiresAt ?? expiresAt),
                cursor: stored.subscription.cursor,
                deliveryStatus: stored.created ? nil : Self.deliveryStatus(of: stored.subscription)
            )
            return JSONRPCMessage.response(id: request.id, result: .object(try JSONDictionary(encoding: result)))
        } catch {
            return eventsError(request.id, -32603, "Internal error: \(error.localizedDescription)")
        }
    }

    /// Handles `events/unsubscribe`. Idempotent, and scoped to the caller's own
    /// subscriptions: an unknown or foreign key succeeds without effect.
    internal func handleEventsUnsubscribe(_ request: JSONRPCMessage.JSONRPCRequestData) async -> JSONRPCMessage {
        guard let provider = await eventsProvider(for: request) else {
            return eventsError(request.id, -32601, "Method not found")
        }
        guard let principal = await eventsPrincipal() else {
            return eventsError(request.id, -32600, "Event subscriptions require an authenticated caller")
        }
        guard let params = try? request.params?.decoded(EventsUnsubscribeParams.self) else {
            return eventsError(request.id, -32602, "Invalid params")
        }
        let key = MCPEventSubscriptionKey(
            principal: principal,
            name: params.name,
            arguments: params.arguments,
            url: params.delivery.url
        )
        do {
            try await provider.eventSubscriptionStore.remove(key: key)
            return JSONRPCMessage.response(
                id: request.id,
                result: .object(try JSONDictionary(encoding: EventsUnsubscribeResult()))
            )
        } catch {
            return eventsError(request.id, -32603, "Internal error: \(error.localizedDescription)")
        }
    }
}

#else
extension MCPServer {
    /// Webhook subscriptions need the `Server` trait (signing and URL policy).
    internal func handleEventsSubscribe(_ request: JSONRPCMessage.JSONRPCRequestData) async -> JSONRPCMessage {
        JSONRPCMessage.errorResponse(id: request.id, error: .init(code: -32601, message: "Method not found"))
    }

    internal func handleEventsUnsubscribe(_ request: JSONRPCMessage.JSONRPCRequestData) async -> JSONRPCMessage {
        JSONRPCMessage.errorResponse(id: request.id, error: .init(code: -32601, message: "Method not found"))
    }
}
#endif
