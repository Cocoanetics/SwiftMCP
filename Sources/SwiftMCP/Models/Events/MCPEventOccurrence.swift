//
//  MCPEventOccurrence.swift
//  SwiftMCP
//
//  One event occurrence: an entry of an `events/poll` result, the params of
//  `notifications/events/event` and the body of a webhook delivery.
//

import Foundation

/// One event occurrence, as polled, pushed or POSTed to a subscriber's webhook.
public struct MCPEventOccurrence: Codable, Sendable, Equatable {
    /// Stable occurrence identifier shared across subscriptions and delivery modes.
    /// Webhook receivers deduplicate deliveries using the independent `webhook-id` header.
    public let eventId: String
    public let name: String
    /// ISO 8601 time the event occurred.
    public let timestamp: String
    /// Raw received payload. Current servers send objects: scalars use `value`,
    /// arrays use `items`, Void uses `{}`, and object payloads pass through.
    /// Decoded legacy input retains its original shape until re-encoding.
    /// With the `Client` trait, use `payload(as:)` to recover the declared Swift type.
    public let data: JSONValue
    /// Subscription position after this event (push and webhook only; poll carries
    /// it on the result). `nil` when the event type does not support replay.
    public let cursor: String?
    /// Protocol metadata; on `notifications/events/event` it carries the stream's
    /// ``MCPMetaKey/subscriptionId``.
    public let meta: JSONDictionary?

    public init(
        eventId: String,
        name: String,
        timestamp: String,
        data: JSONValue,
        cursor: String? = nil,
        meta: JSONDictionary? = nil
    ) {
        self.eventId = eventId
        self.name = name
        self.timestamp = timestamp
        self.data = MCPEventPayload.normalize(data)
        self.cursor = cursor
        self.meta = meta
    }

    private enum CodingKeys: String, CodingKey {
        case eventId, name, timestamp, data, cursor
        case meta = "_meta"
    }

    // Keep synthesized decoding: foreign/legacy input must retain its raw data.
    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(eventId, forKey: .eventId)
        try container.encode(name, forKey: .name)
        try container.encode(timestamp, forKey: .timestamp)
        try container.encode(MCPEventPayload.normalizeAndValidate(data, against: nil), forKey: .data)
        try container.encodeIfPresent(cursor, forKey: .cursor)
        try container.encodeIfPresent(meta, forKey: .meta)
    }
}
