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
    /// Stable identifier, also sent as `webhook-id`; receivers deduplicate on it.
    public let eventId: String
    public let name: String
    /// ISO 8601 time the event occurred.
    public let timestamp: String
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
        self.data = data
        self.cursor = cursor
        self.meta = meta
    }

    private enum CodingKeys: String, CodingKey {
        case eventId, name, timestamp, data, cursor
        case meta = "_meta"
    }
}
