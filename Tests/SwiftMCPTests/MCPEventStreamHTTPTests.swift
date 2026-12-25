#if Server
import Foundation
import HTTPTypes
import Testing
@testable import SwiftMCP

@Suite("MCPEvent: events/stream push delivery on Streamable HTTP", .timeLimit(.minutes(1)))
struct MCPEventStreamHTTPTests {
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

    private struct OpenStream {
        let transport: HTTPSSETransport
        let adapter: InMemoryHTTPServerAdapter
        let exchange: InMemoryHTTPServerAdapter.Exchange
        let stream: AsyncStream<Data>
    }

    private func openHTTPStream(_ server: StreamTestServer) async throws -> OpenStream {
        let transport = HTTPSSETransport(server: server)
        let adapter = InMemoryHTTPServerAdapter(engine: transport)
        let exchange = await adapter.send(
            method: .post, path: "/mcp", headerFields: httpHeaders(),
            body: try HTTPTransportTestHelpers.encode(EventStreamTestWire.streamRequest(
                id: 9, EventsStreamParams(name: "buildFinished", heartbeatMs: 20_000)
            ))
        )
        #expect(exchange.status == .ok)
        guard case .sse(let stream) = exchange.body else {
            Issue.record("expected an SSE body")
            throw CancellationError()
        }
        return OpenStream(transport: transport, adapter: adapter, exchange: exchange, stream: stream)
    }

    @Test("HTTP: an open events/stream counts as a connection; a finished tools/call does not")
    func httpEventStreamCountsAsConnection() async throws {
        let server = StreamTestServer()
        let opened = try await openHTTPStream(server)
        let manager = opened.transport.sessionManager

        // Bound before the handler accepts: the route noted the push stream
        // before the adapter registered the connection.
        #expect(await manager.connectionCount == 1)
        #expect(await manager.channelCount == 1)
        let streamID = try #require(await manager.activeStreamIDs().first)
        #expect(await manager.isConnectionStream(streamID))

        var iterator = opened.stream.makeAsyncIterator()
        let active = await sseMessages(&iterator, count: 1)
        #expect(active.first?.method == MCPEventsExtension.Notification.active)
        #expect(await manager.connectionCount == 1)

        let call = await opened.adapter.send(
            method: .post, path: "/mcp",
            headerFields: [
                .accept: "application/json, text/event-stream", .contentType: "application/json",
                .mcpProtocolVersion: "2026-07-28", .mcpMethod: "tools/call", .mcpName: "echo"
            ],
            body: try HTTPTransportTestHelpers.encode(JSONRPCMessage.request(
                id: 4, method: "tools/call",
                params: .object([
                    "_meta": EventStreamTestWire.meta,
                    "name": .string("echo"),
                    "arguments": .object(["text": .string("hi")])
                ])
            ))
        )
        #expect(call.status == .ok)
        guard case .sse(let callStream) = call.body else {
            Issue.record("expected the tools/call reply on an SSE stream")
            return
        }
        for await _ in callStream {}
        #expect(await EventStreamTestWire.eventually { await manager.connectionCount == 1 })
        #expect(await manager.channelCount == 1)

        opened.exchange.connection?.terminate()
        #expect(await EventStreamTestWire.eventually { await manager.connectionCount == 0 })
    }

    @Test("HTTP: ending events/stream records the removal while the socket stays up")
    func httpEventStreamEndRetiresTheConnectionWhileSocketStaysUp() async throws {
        let server = StreamTestServer()
        let opened = try await openHTTPStream(server)
        let manager = opened.transport.sessionManager
        var iterator = opened.stream.makeAsyncIterator()
        _ = await sseMessages(&iterator, count: 1)
        let streamID = try #require(await manager.activeStreamIDs().first)
        #expect(await manager.announcedConnectionIDs.contains(streamID))

        // Server close finishes the POST stream. The response asked for
        // keep-alive, so the socket is still up when the connection stops counting.
        await server.closeEventStreams()
        while await iterator.next() != nil {}

        #expect(await EventStreamTestWire.eventually { await manager.connectionCount == 0 })
        #expect(opened.exchange.connection?.isConnected == true)
        #expect(await manager.retiredConnectionIDs.contains(streamID))
        #expect(await !manager.announcedConnectionIDs.contains(streamID))

        opened.exchange.connection?.terminate()
        #expect(await EventStreamTestWire.eventually {
            await !manager.retiredConnectionIDs.contains(streamID)
        })
        #expect(await manager.connectionCount == 0)
    }

    @Test("HTTP: active first, a live event, a heartbeat, then terminated and the empty result on close")
    func httpStreamLifecycle() async throws {
        let server = StreamTestServer()
        var iterator = try await openHTTPStream(server).stream.makeAsyncIterator()

        let active = await sseMessages(&iterator, count: 1)
        #expect(active.first?.method == MCPEventsExtension.Notification.active)
        #expect(active.first?.params?["heartbeatMs"]?.intValue == 20_000)
        #expect(active.first.flatMap(EventStreamTestWire.subscriptionID) == .integer(9))

        try await server.emit("buildFinished", "one", eventId: "e1")
        let event = await sseMessages(&iterator, count: 1)
        #expect(event.first?.method == MCPEventsExtension.Notification.event)
        #expect(event.first?.params?["eventId"]?.stringValue == "e1")
        #expect(event.first.flatMap(EventStreamTestWire.subscriptionID) == .integer(9))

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
        #expect(ending.last.flatMap(EventStreamTestWire.subscriptionID) == .integer(9))
        while await iterator.next() != nil {}
    }

    @Test("HTTP: a client disconnect unregisters the stream")
    func httpDisconnectUnregisters() async throws {
        let server = StreamTestServer()
        let opened = try await openHTTPStream(server)
        var iterator = opened.stream.makeAsyncIterator()
        _ = await sseMessages(&iterator, count: 1)   // active
        #expect(await server.eventStreamRegistry.streamIDs == [.integer(9)])

        opened.exchange.connection?.terminate()
        #expect(await EventStreamTestWire.eventually { await server.eventStreamRegistry.streamIDs.isEmpty })
        #expect(await EventStreamTestWire.eventually { await opened.transport.sessionManager.sessionIDs.isEmpty })
    }

    @Test("HTTP: a stream registering after its request stream's client left is cancelled at once")
    func lateRegistrationOnClosedStream() async throws {
        let session = Session(id: UUID())
        let closed = UUID()
        await session.requestStreamDisconnected(closed)

        let cancelled = CancelFlag()
        await session.registerEventStream(id: .integer(1), streamID: closed) { cancelled.set() }
        #expect(cancelled.isSet)
        #expect(!(await session.hasEventStream(id: .integer(1))))

        let open = CancelFlag()
        await session.registerEventStream(id: .integer(2), streamID: UUID()) { open.set() }
        #expect(!open.isSet)
        #expect(await session.hasEventStream(id: .integer(2)))
    }
}

private final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}
#endif
