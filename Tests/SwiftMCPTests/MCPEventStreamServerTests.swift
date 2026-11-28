#if Server
import Foundation
import HTTPTypes
import Logging
import Testing
@testable import SwiftMCP

/// A heartbeat clock the test advances by hand: each `sleep` parks until `fire()`.
actor ManualHeartbeatClock {
    private var sleepers: [UUID: CheckedContinuation<Void, Error>] = [:]
    private var waiters: [CheckedContinuation<Void, Never>] = []
    /// Every interval a sleeper asked for, in order.
    private(set) var requested: [TimeInterval] = []

    func sleep(_ interval: TimeInterval) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                sleepers[id] = continuation
                requested.append(interval)
                let waiting = waiters
                waiters = []
                waiting.forEach { $0.resume() }
            }
        } onCancel: {
            Task { await self.cancel(id) }
        }
    }

    private func cancel(_ id: UUID) {
        sleepers.removeValue(forKey: id)?.resume(throwing: CancellationError())
    }

    /// Waits until at least `count` sleepers are parked.
    func waitForSleepers(_ count: Int) async {
        while sleepers.count < count {
            await withCheckedContinuation { waiters.append($0) }
        }
    }

    /// Ends every parked sleep.
    func fire() {
        let parked = sleepers
        sleepers = [:]
        parked.values.forEach { $0.resume() }
    }
}

@MCPServer(name: "StreamTestServer", version: "1.0")
actor StreamTestServer {
    nonisolated let clock = ManualHeartbeatClock()

    nonisolated var eventStreamConfiguration: MCPEventStreamConfiguration {
        let clock = clock
        return MCPEventStreamConfiguration(
            defaultHeartbeat: 30, minHeartbeat: 10, maxHeartbeat: 60,
            sleep: { try await clock.sleep($0) }
        )
    }

    /// A build finished.
    ///
    /// - Parameter project: Only builds of this project.
    @MCPEvent(delivery: ["poll", "push"])
    func buildFinished(project: String? = nil) -> String { "" }

    /// A deployment finished.
    @MCPEvent(delivery: ["webhook"])
    func deployed() -> String { "" }

    /// Echoes its input.
    /// - Parameter text: The text to echo.
    /// - Returns: The same text.
    @MCPTool(description: "Echoes its input")
    func echo(text: String) -> String { text }
}

/// Records what a stream sends; a send of an event can be held until released.
actor StreamSendRecorder {
    private(set) var messages: [JSONRPCMessage] = []
    private var holdNextEvent = false
    private var held: CheckedContinuation<Void, Never>?
    private var heldWaiters: [CheckedContinuation<Void, Never>] = []
    private var countWaiters: [(Int, CheckedContinuation<Void, Never>)] = []

    func holdNextEventSend() { holdNextEvent = true }

    func record(_ message: JSONRPCMessage) async {
        if holdNextEvent, message.method == MCPEventsExtension.Notification.event {
            holdNextEvent = false
            await withCheckedContinuation { continuation in
                held = continuation
                heldWaiters.forEach { $0.resume() }
                heldWaiters = []
            }
        }
        messages.append(message)
        let ready = countWaiters.filter { messages.count >= $0.0 }
        countWaiters.removeAll { messages.count >= $0.0 }
        ready.forEach { $0.1.resume() }
    }

    /// Waits until a held send is parked.
    func waitUntilHeld() async {
        if held != nil { return }
        await withCheckedContinuation { heldWaiters.append($0) }
    }

    func release() {
        held?.resume()
        held = nil
    }

    func waitForCount(_ count: Int) async {
        if messages.count >= count { return }
        await withCheckedContinuation { countWaiters.append((count, $0)) }
    }
}

@Suite("MCPEvent: events/stream push delivery")
struct MCPEventStreamServerTests {
    private static let logger = Logger(label: "test.event-stream")

    private static let meta: JSONValue = .object([
        MCPMetaKey.protocolVersion: .string("2026-07-28"),
        "accessToken": .string("alice")
    ])

    private func streamRequest(id: Int, _ params: EventsStreamParams) throws -> JSONRPCMessage {
        var dictionary = try JSONDictionary(encoding: params)
        dictionary["_meta"] = Self.meta
        return .request(id: id, method: MCPEventsExtension.streamMethod, params: .object(dictionary))
    }

    private func subscriptionID(_ message: JSONRPCMessage) -> JSONValue? {
        switch message {
        case .notification(let data): return data.params?["_meta"]?[MCPMetaKey.subscriptionId]
        case .response(let data): return data.result?["_meta"]?[MCPMetaKey.subscriptionId]
        default: return nil
        }
    }

    /// Waits, yielding, until `condition` holds; no wall clock involved.
    private func eventually(_ condition: () async -> Bool) async -> Bool {
        for _ in 0..<100_000 {
            if await condition() { return true }
            await Task.yield()
        }
        return await condition()
    }

    /// A served server on an ordered (stdio-like) in-memory line transport.
    private struct Line {
        let server: StreamTestServer
        let transport: InMemoryTransport
        let serveTask: Task<Void, Error>
        var outbound: AsyncStream<[JSONRPCMessage]>.AsyncIterator

        init() {
            let server = StreamTestServer()
            let transport = InMemoryTransport()
            self.server = server
            self.transport = transport
            serveTask = Task {
                try await server.serve(over: [transport], gracefulShutdownSignals: [], logger: MCPEventStreamServerTests.logger)
            }
            outbound = transport.outbound.makeAsyncIterator()
        }

        mutating func next() async throws -> JSONRPCMessage {
            try #require(await outbound.next()?.first)
        }

        func finish() async throws {
            transport.stop()
            try await serveTask.value
        }
    }

    // MARK: - Line transports

    @Test("Line: active first, then replay, a live event and a heartbeat at the granted interval")
    func lineActiveReplayLiveHeartbeat() async throws {
        var line = Line()
        let server = line.server
        let start = try await server.eventLog.head(name: "buildFinished")
        try await server.emit("buildFinished", "zero", eventId: "e0")

        line.transport.clientSends([try streamRequest(
            id: 5, EventsStreamParams(name: "buildFinished", cursor: start, heartbeatMs: 15_000)
        )])

        guard case .notification(let active) = try await line.next() else {
            Issue.record("expected active first")
            return try await line.finish()
        }
        #expect(active.method == MCPEventsExtension.Notification.active)
        let activeParams = try #require(active.params).decoded(EventsActiveNotificationParams.self)
        #expect(activeParams.cursor == start)
        #expect(activeParams.truncated == false)
        #expect(activeParams.heartbeatMs == 15_000)
        #expect(activeParams.meta?[MCPMetaKey.subscriptionId] == .integer(5))

        guard case .notification(let replayed) = try await line.next() else {
            Issue.record("expected the replayed event")
            return try await line.finish()
        }
        #expect(replayed.method == MCPEventsExtension.Notification.event)
        #expect(replayed.params?["eventId"]?.stringValue == "e0")
        #expect(replayed.params?["_meta"]?[MCPMetaKey.subscriptionId] == .integer(5))

        let live = try await server.emit("buildFinished", "one", eventId: "e1")
        guard case .notification(let event) = try await line.next() else {
            Issue.record("expected the live event")
            return try await line.finish()
        }
        let occurrence = try #require(event.params).decoded(MCPEventOccurrence.self)
        #expect(occurrence.eventId == "e1")
        #expect(occurrence.data == .string("one"))
        #expect(occurrence.cursor != nil)
        #expect(occurrence.meta?[MCPMetaKey.subscriptionId] == .integer(5))
        _ = live

        await server.clock.waitForSleepers(1)
        #expect(await server.clock.requested == [15])
        await server.clock.fire()
        guard case .notification(let heartbeat) = try await line.next() else {
            Issue.record("expected a heartbeat")
            return try await line.finish()
        }
        #expect(heartbeat.method == MCPEventsExtension.Notification.heartbeat)
        #expect(heartbeat.params?["cursor"]?.stringValue == occurrence.cursor)
        #expect(subscriptionID(.notification(heartbeat)) == .integer(5))

        // The next interval is the same, and the suggestion was clamped into range.
        await server.clock.waitForSleepers(1)
        #expect(await server.clock.requested == [15, 15])

        try await line.finish()
    }

    @Test("Line: the requested heartbeat is clamped to the server's range")
    func lineHeartbeatClamped() async throws {
        var line = Line()
        line.transport.clientSends([try streamRequest(id: 1, EventsStreamParams(name: "buildFinished", heartbeatMs: 1))])
        guard case .notification(let active) = try await line.next() else {
            Issue.record("expected active")
            return try await line.finish()
        }
        #expect(active.params?["heartbeatMs"]?.intValue == 10_000)
        try await line.finish()
    }

    @Test("Line: notifications/cancelled stops the stream")
    func lineCancelledStopsStream() async throws {
        var line = Line()
        let server = line.server
        line.transport.clientSends([try streamRequest(id: 5, EventsStreamParams(name: "buildFinished"))])
        _ = try await line.next()   // active
        #expect(await server.eventStreamRegistry.streamIDs == [.integer(5)])
        #expect(await line.transport.session.hasEventStream(id: .integer(5)))

        line.transport.clientSends([.notification(method: "notifications/cancelled", params: .object([
            "requestId": .integer(5), "_meta": Self.meta
        ]))])
        #expect(await eventually { await server.eventStreamRegistry.streamIDs.isEmpty })
        #expect(!(await line.transport.session.hasEventStream(id: .integer(5))))

        // Nothing more of the stream: no event, no final result before the reply.
        try await server.emit("buildFinished", "late")
        line.transport.clientSends([.request(id: 6, method: "tools/call", params: .object([
            "name": .string("echo"), "arguments": .object(["text": .string("hi")]), "_meta": Self.meta
        ]))])
        guard case .response(let reply) = try await line.next() else {
            Issue.record("expected the tools/call reply next")
            return try await line.finish()
        }
        #expect(reply.id == .integer(6))
        try await line.finish()
    }

    @Test("Line: closing the provider's streams sends terminated, then the empty result")
    func lineCloseSendsTerminatedAndResult() async throws {
        var line = Line()
        line.transport.clientSends([try streamRequest(id: 5, EventsStreamParams(name: "buildFinished"))])
        _ = try await line.next()   // active

        await line.server.closeEventStreams()
        guard case .notification(let terminated) = try await line.next() else {
            Issue.record("expected terminated")
            return try await line.finish()
        }
        #expect(terminated.method == MCPEventsExtension.Notification.terminated)
        #expect(subscriptionID(.notification(terminated)) == .integer(5))
        #expect(terminated.params?["error"] != nil)

        let final = try await line.next()
        guard case .response(let result) = final else {
            Issue.record("expected the final result, got \(final)")
            return try await line.finish()
        }
        #expect(result.id == .integer(5))
        #expect(try result.result.map { try $0.decoded(EventsStreamResult.self) }?.resultType == "complete")
        #expect(subscriptionID(final) == .integer(5))
        #expect(!(await line.transport.session.hasEventStream(id: .integer(5))))
        try await line.finish()
    }

    @Test("Line: two streams and a tools/call make progress together on one connection")
    func lineTwoStreamsAndToolCall() async throws {
        var line = Line()
        let server = line.server
        line.transport.clientSends([try streamRequest(
            id: 1, EventsStreamParams(name: "buildFinished", arguments: .object(["project": .string("A")]))
        )])
        line.transport.clientSends([try streamRequest(id: 2, EventsStreamParams(name: "buildFinished"))])
        line.transport.clientSends([.request(id: 3, method: "tools/call", params: .object([
            "name": .string("echo"), "arguments": .object(["text": .string("hi")]), "_meta": Self.meta
        ]))])

        var actives: Set<JSONValue> = []
        var replied = false
        while actives.count < 2 || !replied {
            switch try await line.next() {
            case .notification(let note) where note.method == MCPEventsExtension.Notification.active:
                actives.insert(try #require(subscriptionID(.notification(note))))
            case .response(let reply):
                #expect(reply.id == .integer(3))
                replied = true
            case let other:
                Issue.record("unexpected \(other)")
                return try await line.finish()
            }
        }
        #expect(actives == [.integer(1), .integer(2)])

        try await server.emit("buildFinished", "b", eventId: "b", attributes: .object(["project": .string("B")]))
        try await server.emit("buildFinished", "a", eventId: "a", attributes: .object(["project": .string("A")]))
        var received: [String] = []
        for _ in 0..<3 {
            guard case .notification(let event) = try await line.next() else {
                Issue.record("expected events")
                return try await line.finish()
            }
            let id = try #require(subscriptionID(.notification(event))?.intValue)
            received.append("\(id):\(event.params?["eventId"]?.stringValue ?? "")")
        }
        #expect(received.sorted() == ["1:a", "2:a", "2:b"])

        // Session teardown cancels every stream of the connection.
        await line.transport.session.disconnectRequests()
        #expect(await eventually { await server.eventStreamRegistry.streamIDs.isEmpty })
        try await line.finish()
    }

    @Test("events/stream on a webhook-only event is -32026 for the push mode")
    func webhookOnlyEvent() async throws {
        var line = Line()
        line.transport.clientSends([try streamRequest(id: 1, EventsStreamParams(name: "deployed"))])
        guard case .errorResponse(let error) = try await line.next() else {
            Issue.record("expected -32026")
            return try await line.finish()
        }
        #expect(error.error.code == -32026)
        #expect(error.error.data?["feature"]?.stringValue == "deliveryMode")
        #expect(error.error.data?["value"]?.stringValue == "push")
        #expect(await line.server.eventStreamRegistry.streamIDs.isEmpty)
        try await line.finish()
    }

    // MARK: - Buffer overflow

    @Test("A full buffer ends the registry entry with overflow without blocking publish")
    func registryOverflow() async throws {
        let registry = MCPEventStreamRegistry()
        let subscription = await registry.register(
            id: .integer(1), principal: "p", name: "e", filter: .object([:]), capacity: 2
        )
        for index in 1...3 {
            await registry.publish(MCPEventLogRecord(
                occurrence: MCPEventOccurrence(eventId: "e\(index)", name: "e", timestamp: "t", data: .null),
                attributes: .object([:]), date: Date()
            ))
        }
        #expect(subscription.ending.reason == .overflow)
        #expect(await registry.streamIDs.isEmpty)
        var buffered: [String] = []
        for await item in subscription.items {
            if case .event(let record) = item { buffered.append(record.occurrence.eventId) }
        }
        #expect(buffered == ["e1", "e2"])
    }

    @Test("After an overflow the stream re-sends active and resumes from the log")
    func overflowResumesFromLog() async throws {
        let server = StreamTestServer()
        let recorder = StreamSendRecorder()
        let runner = MCPEventStreamRunner(
            id: .integer(4),
            params: EventsStreamParams(name: "buildFinished"),
            principal: "p",
            log: server.eventLog,
            registry: server.eventStreamRegistry,
            configuration: MCPEventStreamConfiguration(bufferCapacity: 2, sleep: { try await server.clock.sleep($0) }),
            send: { await recorder.record($0) }
        )
        let task = Task { await runner.run() }
        await recorder.waitForCount(1)   // active

        await recorder.holdNextEventSend()
        try await server.emit("buildFinished", "1", eventId: "e1")
        await recorder.waitUntilHeld()
        for index in 2...4 { try await server.emit("buildFinished", "\(index)", eventId: "e\(index)") }
        await recorder.release()

        await recorder.waitForCount(6)
        let messages = await recorder.messages
        let summary = messages.map { message -> String in
            if message.method == MCPEventsExtension.Notification.active { return "active" }
            return message.params?["eventId"]?.stringValue ?? message.method ?? "?"
        }
        #expect(summary == ["active", "e1", "e2", "e3", "active", "e4"])
        #expect(messages[4].params?["truncated"]?.boolValue == false)

        task.cancel()
        #expect(await task.value == .cancelled)
        #expect(await server.eventStreamRegistry.streamIDs.isEmpty)
    }

    // MARK: - Streamable HTTP

    private func httpHeaders() -> HTTPFields {
        [
            .accept: "application/json, text/event-stream", .contentType: "application/json",
            .mcpProtocolVersion: "2026-07-28", .mcpMethod: MCPEventsExtension.streamMethod,
            .mcpName: "buildFinished"
        ]
    }

    /// Reads the open stream until `count` SSE events arrived, returning their messages.
    private func sseMessages(_ iterator: inout AsyncStream<Data>.AsyncIterator, count: Int) async -> [JSONRPCMessage] {
        var buffer = ""
        var result: [JSONRPCMessage] = []
        while result.count < count, let chunk = await iterator.next() {
            buffer += String(bytes: chunk, encoding: .utf8) ?? ""
            while let range = buffer.range(of: "\n\n") {
                let block = String(buffer[..<range.lowerBound])
                buffer.removeSubrange(..<range.upperBound)
                for line in block.split(separator: "\n") where line.hasPrefix("data:") {
                    let json = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                    if let message = try? JSONDecoder().decode(JSONRPCMessage.self, from: Data(json.utf8)) {
                        result.append(message)
                    }
                }
            }
        }
        return result
    }

    private func openHTTPStream(
        _ server: StreamTestServer
    ) async throws -> (HTTPSSETransport, InMemoryHTTPServerAdapter.Exchange, AsyncStream<Data>) {
        let transport = HTTPSSETransport(server: server)
        let adapter = InMemoryHTTPServerAdapter(engine: transport)
        let exchange = await adapter.send(
            method: .post, path: "/mcp", headerFields: httpHeaders(),
            body: try HTTPTransportTestHelpers.encode(streamRequest(
                id: 9, EventsStreamParams(name: "buildFinished", heartbeatMs: 20_000)
            ))
        )
        #expect(exchange.status == .ok)
        guard case .sse(let stream) = exchange.body else {
            Issue.record("expected an SSE body")
            throw CancellationError()
        }
        return (transport, exchange, stream)
    }

    @Test("HTTP: active first, a live event, a heartbeat, then terminated and the empty result on close")
    func httpStreamLifecycle() async throws {
        let server = StreamTestServer()
        let (_, _, stream) = try await openHTTPStream(server)
        var iterator = stream.makeAsyncIterator()

        let active = await sseMessages(&iterator, count: 1)
        #expect(active.first?.method == MCPEventsExtension.Notification.active)
        #expect(active.first?.params?["heartbeatMs"]?.intValue == 20_000)
        #expect(active.first.flatMap(subscriptionID) == .integer(9))

        try await server.emit("buildFinished", "one", eventId: "e1")
        let event = await sseMessages(&iterator, count: 1)
        #expect(event.first?.method == MCPEventsExtension.Notification.event)
        #expect(event.first?.params?["eventId"]?.stringValue == "e1")
        #expect(event.first.flatMap(subscriptionID) == .integer(9))

        await server.clock.waitForSleepers(1)
        #expect(await server.clock.requested == [20])
        await server.clock.fire()
        let heartbeat = await sseMessages(&iterator, count: 1)
        #expect(heartbeat.first?.method == MCPEventsExtension.Notification.heartbeat)
        #expect(heartbeat.first?.params?["cursor"] == event.first?.params?["cursor"])

        await server.closeEventStreams()
        let ending = await sseMessages(&iterator, count: 2)
        #expect(ending.first?.method == MCPEventsExtension.Notification.terminated)
        guard case .response(let result)? = ending.last else {
            Issue.record("expected the final result, got \(ending)")
            return
        }
        #expect(result.id == .integer(9))
        #expect(result.result?["resultType"]?.stringValue == "complete")
        #expect(ending.last.flatMap(subscriptionID) == .integer(9))
        while await iterator.next() != nil {}
    }

    @Test("HTTP: a client disconnect unregisters the stream")
    func httpDisconnectUnregisters() async throws {
        let server = StreamTestServer()
        let (transport, exchange, stream) = try await openHTTPStream(server)
        var iterator = stream.makeAsyncIterator()
        _ = await sseMessages(&iterator, count: 1)   // active
        #expect(await server.eventStreamRegistry.streamIDs == [.integer(9)])

        exchange.connection?.terminate()
        #expect(await eventually { await server.eventStreamRegistry.streamIDs.isEmpty })
        #expect(await eventually { await transport.sessionManager.sessionIDs.isEmpty })
    }
}
#endif
