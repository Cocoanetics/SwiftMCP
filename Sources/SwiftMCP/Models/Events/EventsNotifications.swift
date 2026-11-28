//
//  EventsNotifications.swift
//  SwiftMCP
//
//  Payloads of the `notifications/events/*` push-stream notifications.
//

import Foundation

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
