#if Server
import Foundation
import Logging
import Testing
@testable import SwiftMCP

@Suite("MCPEvent: events/stream push delivery", .timeLimit(.minutes(1)))
struct MCPEventStreamServerTests {
    private static let logger = Logger(label: "test.event-stream")

    private static let meta = EventStreamTestWire.meta

    private func streamRequest(id: Int, _ params: EventsStreamParams) throws -> JSONRPCMessage {
        try EventStreamTestWire.streamRequest(id: id, params)
    }

    private func subscriptionID(_ message: JSONRPCMessage) -> JSONValue? {
        EventStreamTestWire.subscriptionID(message)
    }

    private func eventually(_ condition: () async -> Bool) async -> Bool {
        await EventStreamTestWire.eventually(condition)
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
                try await server.serve(
                    over: [transport], gracefulShutdownSignals: [], logger: MCPEventStreamServerTests.logger
                )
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
        #expect(occurrence.data == .object(["value": .string("one")]))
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
        line.transport.clientSends([
            try streamRequest(id: 1, EventsStreamParams(name: "buildFinished", heartbeatMs: 1))
        ])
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
}

extension MCPEventStreamServerTests {
    @Test("Custom replay normalizes legacy data and fails through stream error handling for incompatible payloads")
    func customReplayPayloadsCannotEscapeUnwrapped() async throws {
        for (name, value): (String, JSONValue) in [
            ("scalar", .string("legacy")), ("array", .array([.string("legacy")])),
            ("scalar", .integer(1)), ("scalar", .null), ("scalar", .object(["value": .null]))
        ] {
            let legacy = try legacyEventOccurrence(value, name: name)
            let server = PayloadContractServer(log: PayloadReplayLog(occurrence: legacy))
            let recorder = StreamSendRecorder()
            let metadata = try #require(await server.mcpEventMetadata.first { $0.name == name })
            let runner = MCPEventStreamRunner(
                id: .integer(42), params: EventsStreamParams(name: name, cursor: "start"),
                payloadSchema: metadata.descriptor.payloadSchema,
                principal: "p", log: server.eventLog, registry: server.eventStreamRegistry,
                configuration: MCPEventStreamConfiguration(), send: { await recorder.record($0) }
            )
            let task = Task { await runner.run() }
            await recorder.waitForCount(2)
            if name == "array" || value == .string("legacy") {
                let messages = await recorder.messages
                let message = try #require(messages.first { $0.method == MCPEventsExtension.Notification.event })
                let occurrence = try #require(message.params).decoded(MCPEventOccurrence.self)
                #expect(occurrence.data == .object([name == "array" ? "items" : "value": value]))
                #expect(occurrence.eventId == legacy.eventId)
                #expect(occurrence.timestamp == legacy.timestamp)
                #expect(occurrence.cursor == legacy.cursor)
                #expect(occurrence.meta?["source"] == .string("legacy"))
                #expect(occurrence.meta?[MCPMetaKey.subscriptionId] == .integer(42))
                task.cancel()
                #expect(await task.value == .cancelled)
            } else {
                // Not indexed: the time limit can end the wait above short.
                let afterActive = await recorder.messages.dropFirst()
                guard afterActive.first?.method == MCPEventsExtension.Notification.error else {
                    task.cancel()
                    _ = await task.value
                    Issue.record("incompatible custom-log payload escaped as \(afterActive)")
                    continue
                }
                #expect(await task.value == .failed)
                let messages = await recorder.messages
                #expect(messages.compactMap(\.method) == [
                    MCPEventsExtension.Notification.active, MCPEventsExtension.Notification.error,
                    MCPEventsExtension.Notification.terminated
                ])
                #expect(messages[1].params?["error"]?["code"] == .integer(-32603))
                #expect(messages.last?.isResponse == true)
            }
        }
    }
}

@Suite("MCPEvent: events/stream buffer overflow", .timeLimit(.minutes(1)))
struct MCPEventStreamOverflowTests {
    @Test("A full buffer ends the registry entry with overflow without blocking publish")
    func registryOverflow() async throws {
        let registry = MCPEventStreamRegistry()
        let subscription = await registry.register(
            MCPEventStreamSpec(id: .integer(1), run: UUID(), principal: "p", name: "e", filter: .object([:])),
            capacity: 2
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
            payloadSchema: MCPEventMetadata(name: "buildFinished", parameters: [], returnType: String.self)
                .descriptor.payloadSchema,
            principal: "p",
            log: server.eventLog,
            registry: server.eventStreamRegistry,
            configuration: MCPEventStreamConfiguration(bufferCapacity: 2, sleep: { try await server.clock.sleep($0) }),
            send: { await recorder.record($0) }
        )
        let task = Task { await runner.run() }
        await recorder.waitForCount(1)   // active

        await recorder.holdNext(MCPEventsExtension.Notification.event)
        try await server.emit("buildFinished", "1", eventId: "e1")
        await recorder.waitUntilHeld()
        for index in 2...4 { try await server.emit("buildFinished", "\(index)", eventId: "e\(index)") }
        await recorder.release()

        // e4 comes from the log, which keeps an hour by wall clock. If it never
        // comes, the time limit ends this wait short: nothing below indexes.
        await recorder.waitForCount(6)
        let messages = await recorder.messages
        let summary = messages.map { message -> String in
            if message.method == MCPEventsExtension.Notification.active { return "active" }
            return message.params?["eventId"]?.stringValue ?? message.method ?? "?"
        }
        #expect(summary == ["active", "e1", "e2", "e3", "active", "e4"])
        #expect(messages.dropFirst(4).first?.params?["truncated"]?.boolValue == false)

        task.cancel()
        #expect(await task.value == .cancelled)
        #expect(await server.eventStreamRegistry.streamIDs.isEmpty)
    }
}
#endif
