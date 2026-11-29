//
//  MCPRingBufferEventLog.swift
//  SwiftMCP
//
//  Default in-memory replay log: a bounded window per event name.
//

import Foundation

/// Default ``MCPEventLog``: keeps the latest `capacity` occurrences of each event
/// name, none older than `retention`, in memory.
///
/// Cursors are opaque (`base64("<epoch>:<seq>")`). The epoch is fresh for every
/// log, so after a restart an old cursor is foreign: reading from it, or from a
/// cursor whose occurrences were already evicted, reports `truncated` and
/// starts at the oldest retained occurrence.
public actor MCPRingBufferEventLog: MCPEventLog {
    /// Occurrences kept per event name.
    public let capacity: Int

    /// How long an occurrence is kept, in seconds.
    public let retention: TimeInterval

    private let epoch: String
    /// Position of the latest append, across all names.
    private var sequence: UInt64 = 0
    private var buffers: [String: Buffer] = [:]

    private struct Entry {
        let sequence: UInt64
        let record: MCPEventLogRecord
    }

    private struct Buffer {
        var entries: [Entry] = []
        /// Highest position evicted by capacity or retention.
        var evictedThrough: UInt64 = 0

        mutating func evict(olderThan cutoff: Date) {
            let expired = entries.prefix { $0.record.date < cutoff }
            guard let last = expired.last else { return }
            evictedThrough = max(evictedThrough, last.sequence)
            entries.removeFirst(expired.count)
        }
    }

    public init(capacity: Int = 1024, retention: TimeInterval = 3600) {
        self.capacity = max(1, capacity)
        self.retention = retention
        self.epoch = UUID().uuidString.lowercased()
    }

    public func append(_ occurrence: MCPEventOccurrence, attributes: JSONValue, at date: Date) async throws -> String {
        let data = try MCPEventPayload.normalizeAndValidate(occurrence.data, against: nil)
        sequence += 1
        let cursor = cursor(at: sequence)
        let stored = MCPEventOccurrence(
            eventId: occurrence.eventId,
            name: occurrence.name,
            timestamp: occurrence.timestamp,
            data: data,
            cursor: cursor,
            meta: occurrence.meta
        )
        var buffer = buffers[occurrence.name] ?? Buffer()
        buffer.evict(olderThan: date.addingTimeInterval(-retention))
        buffer.entries.append(Entry(
            sequence: sequence,
            record: MCPEventLogRecord(occurrence: stored, attributes: attributes, date: date)
        ))
        if buffer.entries.count > capacity {
            let overflow = buffer.entries.count - capacity
            buffer.evictedThrough = max(buffer.evictedThrough, buffer.entries[overflow - 1].sequence)
            buffer.entries.removeFirst(overflow)
        }
        buffers[occurrence.name] = buffer
        return cursor
    }

    public func read(
        name: String,
        after cursor: String?,
        maxAge: TimeInterval?,
        limit: Int,
        now: Date
    ) async throws -> MCPEventLogPage {
        let head = self.cursor(at: sequence)
        guard let cursor else {
            return MCPEventLogPage(events: [], nextCursor: head, truncated: false, hasMore: false)
        }
        buffers[name]?.evict(olderThan: now.addingTimeInterval(-retention))
        let buffer = buffers[name] ?? Buffer()

        // A foreign cursor (another epoch, malformed or ahead of the log) replays
        // everything retained and flags the possible gap.
        let after = position(of: cursor)
        var truncated = after.map { buffer.evictedThrough > $0 } ?? true
        var available = buffer.entries.filter { $0.sequence > (after ?? 0) }
        if let maxAge {
            let floor = now.addingTimeInterval(-maxAge)
            let recent = available.filter { $0.record.date >= floor }
            truncated = truncated || recent.count < available.count
            available = recent
        }

        let page = available.prefix(max(0, limit))
        let hasMore = page.count < available.count
        let next = hasMore ? self.cursor(at: page.last?.sequence ?? after ?? 0) : head
        return MCPEventLogPage(events: page.map(\.record), nextCursor: next, truncated: truncated, hasMore: hasMore)
    }

    public func head(name: String) async throws -> String {
        cursor(at: sequence)
    }

    private func cursor(at position: UInt64) -> String {
        Data("\(epoch):\(position)".utf8).base64EncodedString()
    }

    /// The position `cursor` names in this log, or `nil` when it is not one of its cursors.
    private func position(of cursor: String) -> UInt64? {
        guard let data = Data(base64Encoded: cursor),
              let text = String(data: data, encoding: .utf8),
              let separator = text.lastIndex(of: ":"),
              text[..<separator] == epoch,
              let position = UInt64(text[text.index(after: separator)...]),
              position <= sequence else { return nil }
        return position
    }
}
