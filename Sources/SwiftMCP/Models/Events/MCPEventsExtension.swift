//
//  MCPEventsExtension.swift
//  SwiftMCP
//
//  Wire constants for MCP Events, a `2026-07-28` (modern era) feature.
//  Delivery is poll (`events/poll`), push (`events/stream`), webhook
//  (`events/subscribe`), or any subset an event lists.
//

import Foundation

/// Constants for the MCP Events feature (`2026-07-28`).
///
/// An event is delivered by poll, push, webhook, or the subset named by
/// `@MCPEvent(delivery:)`. Omitting that list allows every mode. Requesting a
/// mode the event does not list fails with JSON-RPC `-32026` Unsupported
/// (`data.feature` is `"deliveryMode"` and `data.value` is the mode).
///
/// Poll and push are client-initiated on the open connection, so a subscriber
/// behind NAT can use them. The caller persists the cursor those calls return
/// and sends it on the next poll or stream to resume. Webhook delivery POSTs a
/// Standard Webhooks signed body to a public HTTPS URL.
public enum MCPEventsExtension {
    /// Key under which a server advertises Events in its capabilities.
    public static let capabilityKey = "events"

    /// Identifier used in the string-keyed `capabilities.extensions` map.
    public static let identifier = "io.modelcontextprotocol/events"

    /// Wire capability value — an empty object indicates support.
    public static let capability: JSONValue = .object([:])

    /// Method name of the event-type listing request.
    public static let listMethod = "events/list"

    /// Method name of the webhook subscription request.
    public static let subscribeMethod = "events/subscribe"

    /// Method name of the webhook unsubscription request.
    public static let unsubscribeMethod = "events/unsubscribe"

    /// Method name of the poll request (`events/poll`).
    ///
    /// One page of occurrences after `cursor`. The result's `cursor` is what
    /// the client stores. `truncated` reports a gap; `maxAgeMs` is the replay
    /// floor. See ``EventsPollParams`` and ``EventsPollResult``.
    public static let pollMethod = "events/poll"

    /// Method name of the long-lived push stream request (`events/stream`).
    ///
    /// The server confirms with `notifications/events/active` (granting
    /// `heartbeatMs`), then sends occurrences and heartbeats. The client
    /// treats three silent heartbeat intervals as a dead stream and re-opens
    /// from the last cursor. See ``EventsStreamParams``.
    public static let streamMethod = "events/stream"

    /// Methods whose `params.name` is the event name, mirrored into `Mcp-Name`
    /// on Streamable HTTP.
    public static let namedMethods: Set<String> = [pollMethod, streamMethod, subscribeMethod, unsubscribeMethod]

    /// Push-stream notifications. Each carries the `events/stream` request id in
    /// `_meta` under ``MCPMetaKey/subscriptionId``.
    public enum Notification {
        /// Confirms the stream (and reports a gap with `truncated: true`).
        public static let active = "notifications/events/active"

        /// One event occurrence.
        public static let event = "notifications/events/event"

        /// Keepalive that advances the cursor.
        public static let heartbeat = "notifications/events/heartbeat"

        /// A recoverable failure; the stream stays open.
        public static let error = "notifications/events/error"

        /// The subscription has ended.
        public static let terminated = "notifications/events/terminated"
    }
}

/// Header names of the Standard Webhooks signing scheme used for event delivery.
///
/// See <https://www.standardwebhooks.com>.
public enum StandardWebhooksHeader {
    /// Unique message id, stable across delivery retries.
    public static let id = "webhook-id"

    /// Unix timestamp (seconds) of the delivery attempt.
    public static let timestamp = "webhook-timestamp"

    /// Space-delimited, version-prefixed signature(s), e.g. `v1,<base64>`.
    public static let signature = "webhook-signature"

    /// MCP-specific (not Standard Webhooks) header carrying the subscription `id`,
    /// so the receiver can pick the right secret before parsing the body.
    public static let subscriptionId = "X-MCP-Subscription-Id"
}
