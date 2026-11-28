#if Client
import Foundation
import Testing
@testable import SwiftMCP

@Suite("MCPServerProxy events/poll client")
struct MCPServerProxyEventsPollTests {
    // MARK: - pollEvents

    @Test("pollEvents sends name, arguments and a null cursor, and decodes the result")
    func pollOnce() async throws {
        let fake = makeModernServer { request in
            FakeLineServer.ok(request, [
                "events": .array([]),
                "cursor": .string("c1"),
                "hasMore": .bool(false),
                "nextPollMs": .integer(5000)
            ])
        }
        let proxy = await makeModernProxy(fake, preference: .modern)
        try await proxy.establishConnection(clientName: "t", clientVersion: "1")

        let result = try await proxy.pollEvents(name: "ci.failed", arguments: .object(["project": .string("A")]))
        #expect(result.cursor == "c1")
        #expect(result.nextPollMs == 5000)

        let poll = try #require(fake.requests("events/poll").first)
        #expect(poll.params?["name"]?.stringValue == "ci.failed")
        #expect(poll.params?["arguments"]?["project"]?.stringValue == "A")
        #expect(poll.params?["cursor"] == .null)
        await proxy.disconnect()
    }

    @Test("-32026 Unsupported maps to MCPServerProxyError.unsupported(feature:value:)")
    func unsupportedError() async throws {
        let fake = makeModernServer { request in
            FakeLineServer.fail(request, -32026, data: .object([
                "feature": .string("deliveryMode"),
                "value": .string("poll")
            ]))
        }
        let proxy = await makeModernProxy(fake, preference: .modern)
        try await proxy.establishConnection(clientName: "t", clientVersion: "1")
        do {
            _ = try await proxy.pollEvents(name: "ci.failed")
            Issue.record("expected unsupported")
        } catch MCPServerProxyError.unsupported(let feature, let value) {
            #expect(feature == "deliveryMode")
            #expect(value == .string("poll"))
        }
        await proxy.disconnect()
    }

    // MARK: - pollEventsLoop

    @Test("The loop drains on hasMore, applies the 1000 ms floor and honours a larger nextPollMs")
    func loopTiming() async throws {
        let script = PollScript([
            Self.page(cursor: "c1", hasMore: true, nextPollMs: 5),
            Self.page(cursor: "c2", hasMore: false, nextPollMs: 200),
            Self.page(cursor: "c3", hasMore: false),
            Self.page(cursor: "c4", hasMore: false, nextPollMs: 30_000)
        ])
        let fake = makeModernServer { script.reply(to: $0) }
        let proxy = await makeModernProxy(fake, preference: .modern)
        try await proxy.establishConnection(clientName: "t", clientVersion: "1")

        let sleeps = Recorder<Int>()
        let stream = proxy.pollEventsLoop(name: "ci.failed", cursor: "c0") { milliseconds in
            sleeps.append(milliseconds)
        }
        var cursors: [String?] = []
        do {
            for try await result in stream {
                cursors.append(result.cursor)
            }
            Issue.record("expected the scripted poll error to end the loop")
        } catch MCPServerProxyError.communicationError {
            // The script ran out and answered with an error.
        }

        #expect(cursors == ["c1", "c2", "c3", "c4"])
        #expect(sleeps.values == [1000, 1000, 30_000])
        let sent = fake.requests("events/poll").map { $0.params?["cursor"]?.stringValue }
        #expect(sent == ["c0", "c1", "c2", "c3", "c4"])
        await proxy.disconnect()
    }

    @Test("A custom floor raises short nextPollMs values")
    func loopCustomFloor() async throws {
        let script = PollScript([
            .object(["events": .array([]), "cursor": .null, "hasMore": .bool(false), "nextPollMs": .integer(2000)])
        ])
        let fake = makeModernServer { script.reply(to: $0) }
        let proxy = await makeModernProxy(fake, preference: .modern)
        try await proxy.establishConnection(clientName: "t", clientVersion: "1")

        let sleeps = Recorder<Int>()
        let stream = proxy.pollEventsLoop(name: "ci.failed", minimumIntervalMs: 5000) { sleeps.append($0) }
        await #expect(throws: MCPServerProxyError.self) {
            for try await _ in stream {}
        }
        #expect(sleeps.values == [5000])
        // A null cursor from a non-replay event type is sent back as null.
        #expect(fake.requests("events/poll").map { $0.params?["cursor"] } == [.null, .null])
        await proxy.disconnect()
    }

    @Test("Cancelling the consumer stops the loop while it sleeps")
    func loopStopsOnCancel() async throws {
        let script = PollScript([
            .object(["events": .array([]), "cursor": .string("c1"), "hasMore": .bool(false)])
        ])
        let fake = makeModernServer { script.reply(to: $0) }
        let proxy = await makeModernProxy(fake, preference: .modern)
        try await proxy.establishConnection(clientName: "t", clientVersion: "1")

        let (signals, signal) = Self.signalStream()
        let stream = proxy.pollEventsLoop(name: "ci.failed") { _ in
            signal.yield("sleeping")
            do {
                try await Task.sleep(nanoseconds: .max / 2)
            } catch {
                signal.yield("cancelled")
                throw error
            }
        }
        let consumer = Task {
            var count = 0
            for try await _ in stream {
                count += 1
            }
            return count
        }

        var iterator = signals.makeAsyncIterator()
        #expect(await iterator.next() == "sleeping")
        consumer.cancel()
        #expect(await iterator.next() == "cancelled")
        _ = try await consumer.value
        #expect(fake.requests("events/poll").count == 1)
        await proxy.disconnect()
    }

    @Test("Breaking out of the loop stops polling even while the sequence is retained")
    func loopStopsWhenIterationStops() async throws {
        let script = PollScript([
            Self.page(cursor: "c1", hasMore: false),
            Self.page(cursor: "c2", hasMore: false)
        ])
        let fake = makeModernServer { script.reply(to: $0) }
        let proxy = await makeModernProxy(fake, preference: .modern)
        try await proxy.establishConnection(clientName: "t", clientVersion: "1")

        let sleeps = Recorder<Int>()
        let sequence = proxy.pollEventsLoop(name: "ci.failed") { sleeps.append($0) }
        for try await _ in sequence {
            break
        }
        // Polling happens only inside next(): one poll, and no wait after it.
        #expect(fake.requests("events/poll").count == 1)
        #expect(sleeps.values.isEmpty)
        withExtendedLifetime(sequence) {}
        await proxy.disconnect()
    }

    // MARK: - Routing headers

    @Test("events/poll and events/stream carry Mcp-Name and Mcp-Param-* from the events/list inputSchema")
    func routingHeaders() async throws {
        let fake = makeModernServer { request in
            guard request.method == "events/list" else {
                return FakeLineServer.fail(request, -32601)
            }
            return FakeLineServer.ok(request, ["events": .array([.object([
                "name": .string("incident.created"),
                "inputSchema": .object(["type": .string("object"), "properties": .object([
                    "region": .object(["type": .string("string"), "x-mcp-header": .string("Region")]),
                    "team": .object(["type": .string("string"), "x-mcp-header": .bool(true)]),
                    "severity": .object(["type": .string("string")])
                ])])
            ])])])
        }
        let proxy = await makeModernProxy(fake, preference: .modern)
        try await proxy.establishConnection(clientName: "t", clientVersion: "1")

        let arguments: JSONValue = .object([
            "region": .string("us-west1"), "team": .string("Zürich"), "severity": .string("high")
        ])
        for method in [MCPEventsExtension.pollMethod, MCPEventsExtension.streamMethod] {
            let message = JSONRPCMessage.request(id: 1, method: method, params: .object([
                "name": .string("incident.created"), "arguments": arguments, "cursor": .null
            ]))
            let headers = try await proxy.modernRequestHeaders(for: message)
            #expect(headers["Mcp-Method"] == method)
            #expect(headers["Mcp-Name"] == "incident.created")
            #expect(headers["Mcp-Param-Region"] == "us-west1")
            #expect(headers["Mcp-Param-team"] == "=?base64?\(Data("Zürich".utf8).base64EncodedString())?=")
            #expect(headers["Mcp-Param-severity"] == nil)
        }
        // The annotations are loaded from events/list once and then cached.
        #expect(fake.requests("events/list").count == 1)

        let list = JSONRPCMessage.request(id: 2, method: MCPEventsExtension.listMethod, params: nil)
        let listHeaders = try await proxy.modernRequestHeaders(for: list)
        #expect(listHeaders["Mcp-Name"] == nil)
        await proxy.disconnect()
    }

    @Test("listEvents refreshes the event-header cache")
    func listEventsFillsHeaderCache() async throws {
        let fake = makeModernServer { request in
            FakeLineServer.ok(request, ["events": .array([.object([
                "name": .string("e"),
                "inputSchema": .object(["properties": .object([
                    "region": .object(["x-mcp-header": .bool(true)])
                ])])
            ])])])
        }
        let proxy = await makeModernProxy(fake, preference: .modern)
        try await proxy.establishConnection(clientName: "t", clientVersion: "1")
        _ = try await proxy.listEvents()
        #expect(await proxy.eventHeaderParameters == ["e": ["region": "region"]])
        await proxy.disconnect()
    }

    @Test("A paginated listEvents does not count as a complete header cache")
    func paginatedListEventsLoadsAllPages() async throws {
        let fake = makeModernServer { request in
            guard request.method == "events/list" else {
                return FakeLineServer.fail(request, -32601)
            }
            let secondPage = request.params?["cursor"]?.stringValue == "p2"
            var page: JSONDictionary = ["events": .array([.object([
                "name": .string(secondPage ? "late" : "early"),
                "inputSchema": .object(["properties": .object([
                    "region": .object(["x-mcp-header": .string("Region")])
                ])])
            ])])]
            if !secondPage {
                page["nextCursor"] = .string("p2")
            }
            return FakeLineServer.ok(request, page)
        }
        let proxy = await makeModernProxy(fake, preference: .modern)
        try await proxy.establishConnection(clientName: "t", clientVersion: "1")

        _ = try await proxy.listEvents()
        #expect(await proxy.eventHeaderParameters == nil)

        let poll = JSONRPCMessage.request(id: 1, method: MCPEventsExtension.pollMethod, params: .object([
            "name": .string("late"), "arguments": .object(["region": .string("eu")])
        ]))
        let headers = try await proxy.modernRequestHeaders(for: poll)
        #expect(headers["Mcp-Param-Region"] == "eu")
        #expect(await proxy.eventHeaderParameters?.keys.sorted() == ["early", "late"])
        await proxy.disconnect()
    }

    // MARK: - Helpers

    private static func page(cursor: String, hasMore: Bool, nextPollMs: Int? = nil) -> JSONValue {
        var result: JSONDictionary = ["events": .array([]), "cursor": .string(cursor), "hasMore": .bool(hasMore)]
        result["nextPollMs"] = nextPollMs.map { .integer($0) }
        return .object(result)
    }

    private static func signalStream() -> (AsyncStream<String>, AsyncStream<String>.Continuation) {
        var continuation: AsyncStream<String>.Continuation!
        let stream = AsyncStream<String> { continuation = $0 }
        return (stream, continuation)
    }
}

/// Answers successive `events/poll` requests with scripted results, then with an error.
private final class PollScript: @unchecked Sendable {
    private let lock = NSLock()
    private var results: [JSONValue]

    init(_ results: [JSONValue]) {
        self.results = results
    }

    func reply(to request: JSONRPCMessage.JSONRPCRequestData) -> JSONRPCMessage {
        lock.lock()
        defer { lock.unlock() }
        guard request.method == "events/poll", !results.isEmpty,
              let result = results.removeFirst().dictionaryValue else {
            return FakeLineServer.fail(request, -32603)
        }
        return FakeLineServer.ok(request, result)
    }
}

/// Thread-safe append-only log for values captured in `@Sendable` closures.
private final class Recorder<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Value] = []

    func append(_ value: Value) {
        lock.lock()
        storage.append(value)
        lock.unlock()
    }

    var values: [Value] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}
#endif
