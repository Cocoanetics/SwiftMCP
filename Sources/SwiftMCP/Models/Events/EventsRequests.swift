//
//  EventsRequests.swift
//  SwiftMCP
//
//  Params and results for `events/list`, `events/subscribe`,
//  `events/unsubscribe`, `events/poll` and `events/stream`, and the payloads of
//  the `notifications/events/*` push-stream notifications.
//

import Foundation

/// Params of `events/list`.
public struct EventsListParams: Codable, Sendable, Equatable {
    /// Pagination cursor from a previous result's `nextCursor`.
    public let cursor: String?

    public init(cursor: String? = nil) {
        self.cursor = cursor
    }
}

/// Result of `events/list`.
public struct EventsListResult: Codable, Sendable, Equatable {
    public let events: [EventDescriptor]

    /// Cursor for the next page, absent on the last page.
    public let nextCursor: String?

    public init(events: [EventDescriptor], nextCursor: String? = nil) {
        self.events = events
        self.nextCursor = nextCursor
    }
}

/// Webhook delivery target of `events/subscribe` and `events/unsubscribe`.
public struct EventsWebhookDelivery: Codable, Sendable, Equatable {
    /// Delivery mode; `"webhook"` for webhook delivery.
    public let mode: String?

    /// HTTPS URL the server POSTs signed event deliveries to.
    public let url: String

    /// Signing secret (`whsec_` + base64). Sent on subscribe, omitted on unsubscribe.
    public let secret: String?

    public init(mode: String? = "webhook", url: String, secret: String? = nil) {
        self.mode = mode
        self.url = url
        self.secret = secret
    }
}

/// Params of `events/subscribe` (webhook delivery). A repeated subscribe with
/// the same name, arguments and URL refreshes the existing subscription.
public struct EventsSubscribeParams: Codable, Sendable, Equatable {
    /// Event type name, as listed by `events/list`.
    public let name: String

    /// Filter conforming to the event's `inputSchema`.
    public let arguments: JSONValue

    public let delivery: EventsWebhookDelivery

    /// Replay watermark from a previous result; absent or `null` starts fresh.
    public let cursor: String?

    /// Replay floor in milliseconds.
    public let maxAgeMs: Int?

    /// Suggested subscription TTL in milliseconds.
    public let ttlMs: Int?

    public init(
        name: String,
        arguments: JSONValue = .object([:]),
        delivery: EventsWebhookDelivery,
        cursor: String? = nil,
        maxAgeMs: Int? = nil,
        ttlMs: Int? = nil
    ) {
        self.name = name
        self.arguments = arguments
        self.delivery = delivery
        self.cursor = cursor
        self.maxAgeMs = maxAgeMs
        self.ttlMs = ttlMs
    }
}

/// Result of `events/subscribe`.
public struct EventsSubscribeResult: Codable, Sendable, Equatable {
    /// Status of webhook deliveries, present on refresh.
    public struct DeliveryStatus: Codable, Sendable, Equatable {
        public let active: Bool
        public let lastDeliveryAt: String?
        public let lastError: String?
        public let failedSince: String?
        public let throttled: Bool?
        public let retryAfterMs: Int?

        public init(
            active: Bool,
            lastDeliveryAt: String? = nil,
            lastError: String? = nil,
            failedSince: String? = nil,
            throttled: Bool? = nil,
            retryAfterMs: Int? = nil
        ) {
            self.active = active
            self.lastDeliveryAt = lastDeliveryAt
            self.lastError = lastError
            self.failedSince = failedSince
            self.throttled = throttled
            self.retryAfterMs = retryAfterMs
        }
    }

    /// Server-derived routing handle (sent back as `X-MCP-Subscription-Id`).
    public let id: String

    /// ISO 8601 time the subscription must be refreshed before; `nil` for no expiry.
    public let refreshBefore: String?

    /// Safe-to-persist replay watermark.
    public let cursor: String?

    /// `true` if delivery starts later than the supplied cursor.
    public let truncated: Bool?

    public let deliveryStatus: DeliveryStatus?

    public init(
        id: String,
        refreshBefore: String? = nil,
        cursor: String? = nil,
        truncated: Bool? = nil,
        deliveryStatus: DeliveryStatus? = nil
    ) {
        self.id = id
        self.refreshBefore = refreshBefore
        self.cursor = cursor
        self.truncated = truncated
        self.deliveryStatus = deliveryStatus
    }
}

/// Params of `events/unsubscribe`: the compound key (name, arguments, URL) used
/// by subscribe. The server-derived id is not accepted as input.
public struct EventsUnsubscribeParams: Codable, Sendable, Equatable {
    public let name: String
    public let arguments: JSONValue
    public let delivery: EventsWebhookDelivery

    public init(name: String, arguments: JSONValue = .object([:]), delivery: EventsWebhookDelivery) {
        self.name = name
        self.arguments = arguments
        self.delivery = delivery
    }
}

/// Result of `events/unsubscribe` (empty object).
public struct EventsUnsubscribeResult: Codable, Sendable, Equatable {
    public init() {}
}

/// Params of `events/poll`: one subscription per request.
public struct EventsPollParams: Codable, Sendable, Equatable {
    /// Event type name, as listed by `events/list`.
    public let name: String

    /// Filter conforming to the event's `inputSchema`.
    public let arguments: JSONValue

    /// Cursor from the previous poll. `nil` (sent as an explicit `null`) starts
    /// from now; an absent field decodes to `nil` too.
    public let cursor: String?

    /// Replay floor in milliseconds.
    public let maxAgeMs: Int?

    /// Cap on the number of events returned.
    public let maxEvents: Int?

    public init(
        name: String,
        arguments: JSONValue = .object([:]),
        cursor: String? = nil,
        maxAgeMs: Int? = nil,
        maxEvents: Int? = nil
    ) {
        self.name = name
        self.arguments = arguments
        self.cursor = cursor
        self.maxAgeMs = maxAgeMs
        self.maxEvents = maxEvents
    }

    private enum CodingKeys: String, CodingKey {
        case name, arguments, cursor, maxAgeMs, maxEvents
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(name, forKey: .name)
        try container.encode(arguments, forKey: .arguments)
        try container.encode(cursor, forKey: .cursor)
        try container.encodeIfPresent(maxAgeMs, forKey: .maxAgeMs)
        try container.encodeIfPresent(maxEvents, forKey: .maxEvents)
    }
}

/// Result of `events/poll`.
public struct EventsPollResult: Codable, Sendable, Equatable {
    public let events: [MCPEventOccurrence]

    /// Position to pass to the next poll; `nil` when the event type does not
    /// support replay (the client then always polls with `nil`).
    public let cursor: String?

    /// `true` if delivery starts later than the supplied cursor (a possible gap).
    public let truncated: Bool?

    /// `true` when more events are available; poll again immediately.
    public let hasMore: Bool?

    /// Recommended delay before the next poll, in milliseconds.
    public let nextPollMs: Int?

    public init(
        events: [MCPEventOccurrence] = [],
        cursor: String? = nil,
        truncated: Bool? = nil,
        hasMore: Bool? = nil,
        nextPollMs: Int? = nil
    ) {
        self.events = events
        self.cursor = cursor
        self.truncated = truncated
        self.hasMore = hasMore
        self.nextPollMs = nextPollMs
    }

    private enum CodingKeys: String, CodingKey {
        case events, cursor, truncated, hasMore, nextPollMs
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        events = try container.decodeIfPresent([MCPEventOccurrence].self, forKey: .events) ?? []
        cursor = try container.decodeIfPresent(String.self, forKey: .cursor)
        truncated = try container.decodeIfPresent(Bool.self, forKey: .truncated)
        hasMore = try container.decodeIfPresent(Bool.self, forKey: .hasMore)
        nextPollMs = try container.decodeIfPresent(Int.self, forKey: .nextPollMs)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(events, forKey: .events)
        try container.encode(cursor, forKey: .cursor)
        try container.encodeIfPresent(truncated, forKey: .truncated)
        try container.encodeIfPresent(hasMore, forKey: .hasMore)
        try container.encodeIfPresent(nextPollMs, forKey: .nextPollMs)
    }
}

/// Params of `events/stream`: one long-lived push subscription per request.
public struct EventsStreamParams: Codable, Sendable, Equatable {
    public let name: String
    public let arguments: JSONValue

    /// Resume position; `nil` (sent as an explicit `null`) starts from now.
    public let cursor: String?

    /// Replay floor in milliseconds.
    public let maxAgeMs: Int?

    /// Suggested heartbeat interval in milliseconds; the server's grant on
    /// `notifications/events/active` is authoritative.
    public let heartbeatMs: Int?

    public init(
        name: String,
        arguments: JSONValue = .object([:]),
        cursor: String? = nil,
        maxAgeMs: Int? = nil,
        heartbeatMs: Int? = nil
    ) {
        self.name = name
        self.arguments = arguments
        self.cursor = cursor
        self.maxAgeMs = maxAgeMs
        self.heartbeatMs = heartbeatMs
    }

    private enum CodingKeys: String, CodingKey {
        case name, arguments, cursor, maxAgeMs, heartbeatMs
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(name, forKey: .name)
        try container.encode(arguments, forKey: .arguments)
        try container.encode(cursor, forKey: .cursor)
        try container.encodeIfPresent(maxAgeMs, forKey: .maxAgeMs)
        try container.encodeIfPresent(heartbeatMs, forKey: .heartbeatMs)
    }
}

/// Final frame of `events/stream` (`StreamEventsResult`): empty apart from the
/// subscription id in `_meta`. Clients must not depend on receiving it.
public struct EventsStreamResult: Codable, Sendable, Equatable {
    public let meta: JSONDictionary?

    public init(meta: JSONDictionary? = nil) {
        self.meta = meta
    }

    private enum CodingKeys: String, CodingKey {
        case meta = "_meta"
    }
}

/// Params of `notifications/events/active`: the stream is confirmed, or a gap
/// was detected mid-stream (`truncated: true` with a fresh cursor).
public struct EventsActiveNotificationParams: Codable, Sendable, Equatable {
    public let cursor: String?
    public let truncated: Bool?

    /// Granted heartbeat interval in milliseconds.
    public let heartbeatMs: Int?

    public let meta: JSONDictionary?

    public init(cursor: String? = nil, truncated: Bool? = nil, heartbeatMs: Int? = nil, meta: JSONDictionary? = nil) {
        self.cursor = cursor
        self.truncated = truncated
        self.heartbeatMs = heartbeatMs
        self.meta = meta
    }

    private enum CodingKeys: String, CodingKey {
        case cursor, truncated, heartbeatMs
        case meta = "_meta"
    }
}

/// Params of `notifications/events/event`: the occurrence itself, with the
/// subscription id in `_meta`.
public typealias EventsEventNotificationParams = MCPEventOccurrence

/// Params of `notifications/events/heartbeat`: the position checked up to.
public struct EventsHeartbeatNotificationParams: Codable, Sendable, Equatable {
    public let cursor: String?
    public let meta: JSONDictionary?

    public init(cursor: String? = nil, meta: JSONDictionary? = nil) {
        self.cursor = cursor
        self.meta = meta
    }

    private enum CodingKeys: String, CodingKey {
        case cursor
        case meta = "_meta"
    }
}

/// Params of `notifications/events/error` (recoverable) and
/// `notifications/events/terminated` (the subscription has ended).
public struct EventsErrorNotificationParams: Codable, Sendable, Equatable {
    public let error: JSONRPCError
    public let meta: JSONDictionary?

    public init(error: JSONRPCError, meta: JSONDictionary? = nil) {
        self.error = error
        self.meta = meta
    }

    private enum CodingKeys: String, CodingKey {
        case error
        case meta = "_meta"
    }
}

/// Params of `notifications/events/terminated`; same shape as
/// `notifications/events/error`.
public typealias EventsTerminatedNotificationParams = EventsErrorNotificationParams
