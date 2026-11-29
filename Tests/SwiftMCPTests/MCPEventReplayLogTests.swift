import Foundation
import Testing
@testable import SwiftMCP

@Suite("MCPEvent: ring-buffer replay log")
struct MCPEventReplayLogTests {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private func occurrence(_ name: String, _ id: String) -> MCPEventOccurrence {
        MCPEventOccurrence(eventId: id, name: name, timestamp: "2027-01-15T08:00:00Z", data: .string(id))
    }

    @discardableResult
    private func append(
        _ log: MCPRingBufferEventLog, _ name: String, _ id: String, at offset: TimeInterval = 0
    ) async throws -> String {
        try await log.append(occurrence(name, id), attributes: .null, at: start.addingTimeInterval(offset))
    }

    private func ids(_ page: MCPEventLogPage) -> [String] {
        page.events.map(\.occurrence.eventId)
    }

    @Test("Appending decoded legacy scalar and array occurrences normalizes data and preserves attributes")
    func appendNormalizesOccurrence() async throws {
        let values: [(JSONValue, JSONValue)] = [
            (.string("legacy"), .object(["value": .string("legacy")])),
            (.array([.integer(1)]), .object(["items": .array([.integer(1)])]))
        ]
        for (value, expected) in values {
            let log = MCPRingBufferEventLog()
            let origin = try await log.head(name: "scalar")
            let legacy = try legacyEventOccurrence(value)
            #expect(legacy.data == value)
            let attributes: JSONValue = .object(["explicit": .bool(true)])
            let cursor = try await log.append(legacy, attributes: attributes, at: start)
            let page = try await log.read(name: "scalar", after: origin, maxAge: nil, limit: 10, now: start)
            let record = try #require(page.events.first)
            #expect(record.occurrence.data == expected)
            #expect(record.occurrence.eventId == legacy.eventId)
            #expect(record.occurrence.timestamp == legacy.timestamp)
            #expect(record.occurrence.meta == legacy.meta)
            #expect(record.occurrence.cursor == cursor)
            #expect(record.attributes == attributes)
            #expect(record.date == start)
        }
    }

    @Test("Reads return occurrences after the cursor in order, per event name")
    func ordering() async throws {
        let log = MCPRingBufferEventLog()
        let origin = try await log.head(name: "a")
        let first = try await append(log, "a", "1")
        try await append(log, "b", "x")
        let second = try await append(log, "a", "2")
        let third = try await append(log, "a", "3")

        let all = try await log.read(name: "a", after: origin, maxAge: nil, limit: 10, now: start)
        #expect(ids(all) == ["1", "2", "3"])
        #expect(all.events.map(\.occurrence.cursor) == [first, second, third])
        #expect(!all.truncated)
        #expect(!all.hasMore)
        #expect(all.nextCursor == (try await log.head(name: "a")))

        let rest = try await log.read(name: "a", after: first, maxAge: nil, limit: 10, now: start)
        #expect(ids(rest) == ["2", "3"])
        let none = try await log.read(name: "a", after: third, maxAge: nil, limit: 10, now: start)
        #expect(none.events.isEmpty)
        #expect(!none.truncated)
    }

    @Test("A nil cursor starts at the head")
    func nilCursorIsHead() async throws {
        let log = MCPRingBufferEventLog()
        try await append(log, "a", "1")
        let page = try await log.read(name: "a", after: nil, maxAge: nil, limit: 10, now: start)
        #expect(page.events.isEmpty)
        #expect(!page.truncated)
        #expect(page.nextCursor == (try await log.head(name: "a")))

        try await append(log, "a", "2")
        let next = try await log.read(name: "a", after: page.nextCursor, maxAge: nil, limit: 10, now: start)
        #expect(ids(next) == ["2"])
    }

    @Test("limit pages through the log with hasMore")
    func pagination() async throws {
        let log = MCPRingBufferEventLog()
        let origin = try await log.head(name: "a")
        for id in ["1", "2", "3"] { try await append(log, "a", id) }

        let first = try await log.read(name: "a", after: origin, maxAge: nil, limit: 2, now: start)
        #expect(ids(first) == ["1", "2"])
        #expect(first.hasMore)
        #expect(first.nextCursor == first.events.last?.occurrence.cursor)
        let second = try await log.read(name: "a", after: first.nextCursor, maxAge: nil, limit: 2, now: start)
        #expect(ids(second) == ["3"])
        #expect(!second.hasMore)
    }

    @Test("Overflowing the capacity truncates a cursor past the buffer tail")
    func overflow() async throws {
        let log = MCPRingBufferEventLog(capacity: 2)
        let origin = try await log.head(name: "a")
        for id in ["1", "2", "3"] { try await append(log, "a", id) }
        // Other names have their own capacity.
        try await append(log, "b", "x")

        let page = try await log.read(name: "a", after: origin, maxAge: nil, limit: 10, now: start)
        #expect(page.truncated)
        #expect(ids(page) == ["2", "3"])

        let retained = try #require(page.events.first?.occurrence.cursor)
        let fromRetained = try await log.read(name: "a", after: retained, maxAge: nil, limit: 10, now: start)
        #expect(!fromRetained.truncated, "nothing after a retained cursor was lost")
        #expect(ids(fromRetained) == ["3"])
    }

    @Test("A foreign, stale or malformed cursor replays from the oldest retained occurrence")
    func foreignCursor() async throws {
        let previous = MCPRingBufferEventLog()
        try await append(previous, "a", "old")
        let stale = try await previous.head(name: "a")

        let log = MCPRingBufferEventLog()
        try await append(log, "a", "1")
        try await append(log, "a", "2")
        let ahead = Data("whatever:999".utf8).base64EncodedString()
        for cursor in [stale, "not-a-cursor", ahead] {
            let page = try await log.read(name: "a", after: cursor, maxAge: nil, limit: 10, now: start)
            #expect(page.truncated, "\(cursor)")
            #expect(ids(page) == ["1", "2"], "\(cursor)")
            #expect(page.nextCursor == (try await log.head(name: "a")))
        }
    }

    @Test("maxAge hides older occurrences and flags the gap after the cursor")
    func maxAge() async throws {
        let log = MCPRingBufferEventLog()
        let origin = try await log.head(name: "a")
        try await append(log, "a", "old", at: 0)
        let oldCursor = try await log.head(name: "a")
        try await append(log, "a", "new", at: 10)
        let now = start.addingTimeInterval(12)

        let recent = try await log.read(name: "a", after: origin, maxAge: 5, limit: 10, now: now)
        #expect(ids(recent) == ["new"])
        #expect(recent.truncated)

        let wide = try await log.read(name: "a", after: origin, maxAge: 60, limit: 10, now: now)
        #expect(ids(wide) == ["old", "new"])
        #expect(!wide.truncated)

        // The hidden occurrence is before this cursor, so nothing was missed.
        let after = try await log.read(name: "a", after: oldCursor, maxAge: 5, limit: 10, now: now)
        #expect(ids(after) == ["new"])
        #expect(!after.truncated)
    }

    @Test("Occurrences past the retention age are evicted")
    func retention() async throws {
        let log = MCPRingBufferEventLog(retention: 60)
        let origin = try await log.head(name: "a")
        try await append(log, "a", "1", at: 0)
        try await append(log, "a", "2", at: 100)

        let later = start.addingTimeInterval(120)
        let page = try await log.read(name: "a", after: origin, maxAge: nil, limit: 10, now: later)
        #expect(ids(page) == ["2"])
        #expect(page.truncated)
    }

    @Test("Each server gets its own default log")
    func defaultLogPerServer() async throws {
        let first = PollTestServer()
        let second = PollTestServer()
        let firstLog = try #require(first.eventLog as? MCPRingBufferEventLog)
        let again = try #require(first.eventLog as? MCPRingBufferEventLog)
        let secondLog = try #require(second.eventLog as? MCPRingBufferEventLog)
        #expect(firstLog === again)
        #expect(firstLog !== secondLog)
    }
}
