#if Client && Server
import Foundation
import Testing
@testable import SwiftMCP

/// Holds up every resource-updated notification until opened, and records the
/// order in which they were handled.
private final class BlockingResourceHandler: MCPServerProxyResourceNotificationHandling, Sendable {
    let started = HTTPTransportBox<[URL]>([])
    let finished = HTTPTransportBox<[URL]>([])
    let isOpen = HTTPTransportBox(false)

    func mcpServerProxy(_ proxy: MCPServerProxy, resourceUpdatedAt uri: URL) async {
        started.modify { $0.append(uri) }
        while !isOpen.value, !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        finished.modify { $0.append(uri) }
    }
}

private extension MCPServerProxy {
    /// Receives notifications on its stream and retires the stream, all in one turn on the proxy.
    /// The turn is long enough for a queue that runs apart from the proxy to take the first
    /// notification. Returns once the queue has ended.
    func receiveAndRetire(_ notifications: [JSONRPCMessage.JSONRPCNotificationData]) async {
        let queue = openStreamNotificationQueue()
        notifications.forEach {
            queue.enqueue($0)
            Thread.sleep(forTimeInterval: 0.05)
        }
        retireStream()
        await queue.drain()
    }
}

@Suite("Keep-alive liveness", .loopbackShared)
struct KeepAliveLivenessTests {
    private static func resourceUpdates(_ count: Int) -> [JSONRPCMessage.JSONRPCNotificationData] {
        (0..<count).map {
            .init(
                method: "notifications/resources/updated",
                params: .object(["uri": .string("push://resource/\($0)")])
            )
        }
    }

    /// A proxy that is not connected, to handle notifications a test puts into a queue.
    private func unconnectedProxy(handler: BlockingResourceHandler) async throws -> MCPServerProxy {
        let url = try #require(URL(string: "http://127.0.0.1:1/mcp"))
        let proxy = MCPServerProxy(config: .sse(config: MCPServerSseConfig(url: url)))
        await proxy.setResourceNotificationHandler(handler)
        return proxy
    }

    /// Whether the client's answer to a ping reaches the request waiting for it.
    private func pingIsAnswered(_ session: Session) async -> Bool {
        let answered = HTTPTransportBox(false)
        Task {
            answered.value = await (try? session.request(method: "ping")) != nil
        }
        return await HTTPTransportTestHelpers.waitForCondition(timeoutNanoseconds: 10_000_000_000) {
            answered.value
        }
    }

    private func connectedSession(
        of proxy: MCPServerProxy, on transport: HTTPSSETransport
    ) async throws -> Session {
        try await proxy.connect()
        let id = try #require(UUID(uuidString: await proxy.sessionID ?? ""))
        return await transport.sessionManager.session(id: id)
    }

    @Test("A client that answers pings outlives several keep-alive rounds")
    func answeringClientStays() async throws {
        let (transport, baseURL) = try await HTTPTransportTestHelpers.startTransport()
        defer { LoopbackTeardown.run { try? await transport.stop() } }
        let proxy = MCPServerProxy(config: .sse(config: MCPServerSseConfig(url: baseURL.appendingPathComponent("mcp"))))
        await proxy.setEraPreference(.legacy)
        defer { LoopbackTeardown.run { await proxy.disconnect() } }
        let session = try await connectedSession(of: proxy, on: transport)

        for _ in 0..<3 {
            #expect(await pingIsAnswered(session))
            await transport.sessionManager.checkKeepAlive(session, timeout: 10)
            #expect(await transport.sessionManager.sessionIDs.contains(session.id))
        }
    }

    @Test("A blocked notification handler does not delay the answer to a ping")
    func blockedHandlerDoesNotDelayPing() async throws {
        let (transport, baseURL) = try await HTTPTransportTestHelpers.startTransport(server: PushFixtureServer())
        defer { LoopbackTeardown.run { try? await transport.stop() } }
        let proxy = MCPServerProxy(config: .sse(config: MCPServerSseConfig(url: baseURL.appendingPathComponent("mcp"))))
        await proxy.setEraPreference(.legacy)
        defer { LoopbackTeardown.run { await proxy.disconnect() } }
        let handler = BlockingResourceHandler()
        await proxy.setResourceNotificationHandler(handler)
        let session = try await connectedSession(of: proxy, on: transport)

        let uris = try (0..<3).map { try #require(URL(string: "push://resource/\($0)")) }
        for uri in uris {
            try await proxy.subscribeResource(uri: uri)
        }
        for uri in uris {
            await transport.broadcastResourceUpdated(uri: uri)
        }
        #expect(await HTTPTransportTestHelpers.waitForCondition(timeoutNanoseconds: 10_000_000_000) {
            !handler.started.value.isEmpty
        })

        #expect(await pingIsAnswered(session))
        #expect(handler.finished.value.isEmpty)
        #expect(handler.started.value == Array(uris.prefix(1)))

        handler.isOpen.value = true
        #expect(await HTTPTransportTestHelpers.waitForCondition(timeoutNanoseconds: 10_000_000_000) {
            handler.finished.value.count == uris.count
        })
        #expect(handler.finished.value == uris)
    }

    @Test("A message received after the ping keeps the session; silence ends it")
    func receivedMessageCountsAsSignOfLife() async throws {
        let transport = NonSSERecordingTransport()
        let manager = SessionManager(transport: transport)
        let session = await manager.session(id: UUID())
        // Received before the ping, so no sign of life for it.
        await session.recordReceivedMessage()

        // The deadline passes when the test says so, not by the clock.
        let busyDeadline = AsyncStream<Never>.makeStream()
        let busyRound = Task {
            await manager.checkKeepAlive(session, timeout: 30) { _ in for await _ in busyDeadline.stream {} }
        }
        #expect(await HTTPTransportTestHelpers.waitForCondition { !transport.sentMessages.isEmpty })
        await session.recordReceivedMessage()
        busyDeadline.continuation.finish()
        await busyRound.value
        #expect(await manager.sessionIDs == [session.id])

        let silentDeadline = AsyncStream<Never>.makeStream()
        let silentRound = Task {
            await manager.checkKeepAlive(session, timeout: 30) { _ in for await _ in silentDeadline.stream {} }
        }
        #expect(await HTTPTransportTestHelpers.waitForCondition { transport.sentMessages.count == 2 })
        // What the server sends touches the session too, but is no sign of life.
        await session.touchActivity()
        silentDeadline.continuation.finish()
        await silentRound.value
        #expect(await manager.sessionIDs.isEmpty)
    }

    @Test("Disconnecting drops the notifications queued behind the running handler", .timeLimit(.minutes(1)))
    func disconnectDropsQueuedNotifications() async throws {
        let (transport, baseURL) = try await HTTPTransportTestHelpers.startTransport(server: PushFixtureServer())
        defer { LoopbackTeardown.run { try? await transport.stop() } }
        let proxy = MCPServerProxy(config: .sse(config: MCPServerSseConfig(url: baseURL.appendingPathComponent("mcp"))))
        await proxy.setEraPreference(.legacy)
        defer { LoopbackTeardown.run { await proxy.disconnect() } }
        let handler = BlockingResourceHandler()
        await proxy.setResourceNotificationHandler(handler)
        let session = try await connectedSession(of: proxy, on: transport)

        let uris = try (0..<3).map { try #require(URL(string: "push://resource/\($0)")) }
        for uri in uris {
            try await proxy.subscribeResource(uri: uri)
        }
        for uri in uris {
            await transport.broadcastResourceUpdated(uri: uri)
        }
        #expect(await HTTPTransportTestHelpers.waitForCondition { !handler.started.value.isEmpty })
        // The ping follows the updates on the same stream: all three are queued by now.
        #expect(await pingIsAnswered(session))

        let queue = try #require(await proxy.streamNotifications)
        await proxy.disconnect()
        await queue.drain()
        #expect(handler.started.value == Array(uris.prefix(1)))
    }

    @Test("Disconnecting reaches the notifications of a stream that already ended", .timeLimit(.minutes(1)))
    func disconnectReachesEndedStream() async throws {
        let handler = BlockingResourceHandler()
        let proxy = try await unconnectedProxy(handler: handler)
        let queue = await proxy.openStreamNotificationQueue()
        Self.resourceUpdates(3).forEach(queue.enqueue)
        queue.finish()
        #expect(await HTTPTransportTestHelpers.waitForCondition { !handler.started.value.isEmpty })

        await proxy.disconnect()
        await queue.drain()
        #expect(handler.started.value.count == 1)
    }

    @Test("No handler starts any more once the stream is retired", .timeLimit(.minutes(1)))
    func retiredStreamStartsNoHandler() async throws {
        let handler = BlockingResourceHandler()
        let proxy = try await unconnectedProxy(handler: handler)

        await proxy.receiveAndRetire(Self.resourceUpdates(3))
        #expect(handler.started.value.isEmpty)
    }

    @Test("Cancelling a request drops the notifications queued ahead of its response", .timeLimit(.minutes(1)))
    func cancelledDrainDropsQueuedNotifications() async throws {
        let handler = BlockingResourceHandler()
        let proxy = try await unconnectedProxy(handler: handler)
        let queue = await proxy.openStreamNotificationQueue()
        Self.resourceUpdates(3).forEach(queue.enqueue)

        let request = Task { await queue.drain() }
        #expect(await HTTPTransportTestHelpers.waitForCondition { !handler.started.value.isEmpty })
        request.cancel()
        await request.value
        #expect(handler.started.value.count == 1)
    }

    @Test("A request over HTTP is recorded as received")
    func requestIsRecorded() async throws {
        let (transport, baseURL) = try await HTTPTransportTestHelpers.startTransport()
        defer { LoopbackTeardown.run { try? await transport.stop() } }
        let proxy = MCPServerProxy(config: .sse(config: MCPServerSseConfig(url: baseURL.appendingPathComponent("mcp"))))
        await proxy.setEraPreference(.legacy)
        defer { LoopbackTeardown.run { await proxy.disconnect() } }
        let session = try await connectedSession(of: proxy, on: transport)

        let before = await session.receivedMessageCount
        _ = try await proxy.listTools()
        #expect(await session.receivedMessageCount > before)
    }
}
#endif
