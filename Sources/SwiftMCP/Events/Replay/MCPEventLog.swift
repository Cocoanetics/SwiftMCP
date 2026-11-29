//
//  MCPEventLog.swift
//  SwiftMCP
//
//  Replay boundary for `events/poll` (and later push): every emitted occurrence
//  is appended here, and readers resume from an opaque cursor.
//

import Foundation

/// One occurrence kept by an ``MCPEventLog``.
public struct MCPEventLogRecord: Sendable, Equatable {
    /// The occurrence, its ``MCPEventOccurrence/cursor`` set to the position after it.
    public let occurrence: MCPEventOccurrence

    /// Attributes subscriber filters are matched against (the payload when `emit` got none).
    public let attributes: JSONValue

    /// When the occurrence was appended; used for retention and `maxAgeMs`.
    public let date: Date

    public init(occurrence: MCPEventOccurrence, attributes: JSONValue, date: Date) {
        self.occurrence = occurrence
        self.attributes = attributes
        self.date = date
    }
}

/// One page read from an ``MCPEventLog``.
public struct MCPEventLogPage: Sendable, Equatable {
    /// Occurrences after the supplied cursor, oldest first.
    public let events: [MCPEventLogRecord]

    /// Position to resume from: after the last returned occurrence, or the head
    /// when the page reached it.
    public let nextCursor: String

    /// `true` if occurrences after the supplied cursor are no longer available
    /// (an unknown, stale or overflowed cursor, or ones hidden by `maxAge`).
    public let truncated: Bool

    /// `true` when `limit` cut the page short; read again from `nextCursor`.
    public let hasMore: Bool

    public init(events: [MCPEventLogRecord], nextCursor: String, truncated: Bool, hasMore: Bool) {
        self.events = events
        self.nextCursor = nextCursor
        self.truncated = truncated
        self.hasMore = hasMore
    }
}

/// Where emitted occurrences are kept for replay by cursor.
///
/// The default, ``MCPRingBufferEventLog``, keeps a bounded window in memory and
/// loses it on restart. A server with durable storage returns its own log from
/// ``MCPEventProviding/eventLog`` to serve cursors that survive restarts.
///
/// Custom logs must preserve occurrence identity, timestamps, metadata, explicit
/// filter attributes and ordering, and assign the position after each record as
/// its cursor. Store normalized object payloads on append. Decoding older storage
/// may retain scalar/array data: poll and push normalize it and validate it against
/// the resolved event payload schema before sending. Incompatible records fail the
/// poll or stream through its existing error handling; they are not silently dropped.
public protocol MCPEventLog: Sendable {
    /// Records `occurrence` and returns the cursor of the position after it.
    func append(_ occurrence: MCPEventOccurrence, attributes: JSONValue, at date: Date) async throws -> String

    /// Reads up to `limit` occurrences of `name` after `cursor`.
    ///
    /// - Parameters:
    ///   - cursor: A cursor from ``append(_:attributes:at:)``, ``head(name:)`` or a
    ///     previous page; `nil` starts at the head ("from now") and returns nothing.
    ///   - maxAge: Skip occurrences older than this many seconds before `now`.
    func read(
        name: String,
        after cursor: String?,
        maxAge: TimeInterval?,
        limit: Int,
        now: Date
    ) async throws -> MCPEventLogPage

    /// The cursor of the current head of `name`: reading from it returns only
    /// occurrences appended later.
    func head(name: String) async throws -> String
}
