#if Server
import Testing
import SwiftCross
@testable import SwiftMCP

@Suite("MCPServerProxy Streamable HTTP", .loopbackShared)
struct MCPServerProxyStreamableHTTPTests {
    private func startTransport(server: some MCPServer = Calculator()) async throws -> (HTTPSSETransport, URL) {
        let transport = HTTPSSETransport(server: server, host: "127.0.0.1", port: 0)
        try await transport.start()
        let baseURL = URL(string: "http://127.0.0.1:\(transport.port)/mcp")!
        return (transport, baseURL)
    }

    @Test("Proxy connects to streamable HTTP and can ping/list tools")
    func connectAndPing() async throws {
        let (transport, url) = try await startTransport()
        defer { LoopbackTeardown.run { try? await transport.stop() } }

        let proxy = MCPServerProxy(config: .sse(config: MCPServerSseConfig(url: url)))
        defer { LoopbackTeardown.run { await proxy.disconnect() } }

        try await proxy.connect()
        let serverName = await proxy.serverName
        #expect(serverName == "Calculator")

        try await proxy.ping()
        let tools = try await proxy.listTools()
        #expect(!tools.isEmpty)
    }

    @Test("Proxy reuses one URLSession until disconnect")
    func reusesURLSessionUntilDisconnect() async throws {
        let (transport, url) = try await startTransport()
        defer { LoopbackTeardown.run { try? await transport.stop() } }

        let proxy = MCPServerProxy(config: .sse(config: MCPServerSseConfig(url: url)))
        defer { LoopbackTeardown.run { await proxy.disconnect() } }

        try await proxy.connect()
        let connectedSession = try #require(await proxy.urlSession)
        let defaultConfiguration = URLSessionConfiguration.default
        #expect(
            connectedSession.configuration.timeoutIntervalForRequest
                == defaultConfiguration.timeoutIntervalForRequest
        )
        #expect(
            connectedSession.configuration.timeoutIntervalForResource
                == MCPServerProxy.streamTimeout
        )

        let connectedHTTPSession = try #require(await proxy.httpSession)

        try await proxy.ping()
        let sessionAfterPing = try #require(await proxy.urlSession)
        #expect(sessionAfterPing === connectedSession)

        _ = try await proxy.listTools()
        let sessionAfterListTools = try #require(await proxy.urlSession)
        #expect(sessionAfterListTools === connectedSession)

        await proxy.disconnect()
        #expect(await proxy.urlSession == nil)

        try await proxy.connect()
        let reconnectedSession = try #require(await proxy.urlSession)
        // A reconnect always gets a fresh connection wrapper, so nothing started
        // on the old connection can migrate onto it.
        let reconnectedHTTPSession = try #require(await proxy.httpSession)
        #expect(reconnectedHTTPSession !== connectedHTTPSession)
        #if canImport(FoundationNetworking)
        // Off Apple the Foundation session itself is shared and never released:
        // releasing one with a pooled TLS connection aborts (corelibs #5203).
        #expect(reconnectedSession === connectedSession)
        #else
        #expect(reconnectedSession !== connectedSession)
        #endif
        try await proxy.ping()
    }

    @Test("A request held at task startup across disconnect throws instead of using the invalidated session")
    func disconnectDuringRequestStartupThrows() async throws {
        let (transport, url) = try await startTransport()
        defer { LoopbackTeardown.run { try? await transport.stop() } }

        let proxy = MCPServerProxy(config: .sse(config: MCPServerSseConfig(url: url)))
        defer { LoopbackTeardown.run { await proxy.disconnect() } }

        try await proxy.connect()
        let session = try #require(await proxy.httpSession)
        let gate = StartGate()
        session.setStartGate { await gate.pass() }
        let startedTasks = session.startedTasks

        // Hold the request after it captured the session but before it may
        // create a Foundation task, then disconnect underneath it. (#277)
        let ping = Task { try await proxy.ping() }
        await gate.waitForArrival()
        await proxy.disconnect()
        #expect(session.retired)
        #expect(await proxy.urlSession == nil)

        await gate.release()
        await #expect(throws: CancellationError.self) {
            try await ping.value
        }
        #expect(session.startedTasks == startedTasks)
    }

    @Test("A request held across disconnect and reconnect does not migrate onto the new session")
    func staleRequestDoesNotUseReconnectedSession() async throws {
        let (transport, url) = try await startTransport()
        defer { LoopbackTeardown.run { try? await transport.stop() } }

        let proxy = MCPServerProxy(config: .sse(config: MCPServerSseConfig(url: url)))
        defer { LoopbackTeardown.run { await proxy.disconnect() } }

        try await proxy.connect()
        let staleSession = try #require(await proxy.httpSession)
        let gate = StartGate()
        staleSession.setStartGate { await gate.pass() }
        let staleStartedTasks = staleSession.startedTasks

        let ping = Task { try await proxy.ping() }
        await gate.waitForArrival()
        await proxy.disconnect()
        try await proxy.connect()
        let freshSession = try #require(await proxy.httpSession)
        #expect(freshSession !== staleSession)
        let freshStartedTasks = freshSession.startedTasks

        await gate.release()
        await #expect(throws: CancellationError.self) {
            try await ping.value
        }
        #expect(staleSession.startedTasks == staleStartedTasks)
        #expect(freshSession.startedTasks == freshStartedTasks)

        // The reconnected proxy is unaffected by the stale request.
        try await proxy.ping()
        #expect(await proxy.httpSession === freshSession)
    }

    @Test("Requests after disconnect fail without creating another session")
    func requestAfterDisconnectDoesNotCreateSession() async throws {
        let (transport, url) = try await startTransport()
        defer { LoopbackTeardown.run { try? await transport.stop() } }

        let proxy = MCPServerProxy(config: .sse(config: MCPServerSseConfig(url: url)))
        defer { LoopbackTeardown.run { await proxy.disconnect() } }

        try await proxy.connect()
        await proxy.disconnect()

        await #expect(throws: CancellationError.self) {
            try await proxy.ping()
        }
        #expect(await proxy.urlSession == nil)
        await #expect(throws: CancellationError.self) {
            _ = try await proxy.sharedURLSession()
        }
        #expect(await proxy.urlSession == nil)

        try await proxy.connect()
        #expect(await proxy.urlSession != nil)
        try await proxy.ping()
    }

    @Test("Disconnect terminates a request that is already in flight", .timeLimit(.minutes(1)))
    func disconnectTerminatesInFlightRequest() async throws {
        let server = HeldToolServer()
        let (transport, url) = try await startTransport(server: server)
        defer { LoopbackTeardown.run { try? await transport.stop() } }
        defer { LoopbackTeardown.run { await server.release() } }

        let proxy = MCPServerProxy(config: .sse(config: MCPServerSseConfig(url: url)))
        defer { LoopbackTeardown.run { await proxy.disconnect() } }

        try await proxy.connect()
        let call = Task { try await proxy.callToolResult("waitForRelease") }
        let reachedServer = await waitForCondition {
            await server.pendingCount > 0
        }
        #expect(reachedServer)

        await proxy.disconnect()
        await #expect(throws: CancellationError.self) {
            _ = try await call.value
        }
    }

    @Test("Proxy captures the negotiated protocol version and keeps sending matching headers")
    func capturesNegotiatedVersion() async throws {
        let (transport, url) = try await startTransport()
        defer { LoopbackTeardown.run { try? await transport.stop() } }

        let proxy = MCPServerProxy(config: .sse(config: MCPServerSseConfig(url: url)))
        // Exercises the legacy session (Mcp-Session-Id, general GET stream).
        await proxy.setEraPreference(.legacy)
        defer { LoopbackTeardown.run { await proxy.disconnect() } }

        try await proxy.connect()

        // The server echoes the version the client proposed (`latest`).
        let negotiated = await proxy.negotiatedProtocolVersion
        #expect(negotiated == MCPProtocolVersion.latest)

        // A follow-up request now carries the negotiated version in its
        // `MCP-Protocol-Version` header. If the client still sent a mismatching
        // value the server's `validateHTTPProtocolVersion` guard would reject it
        // with HTTP 400, so a successful ping proves the header agrees.
        try await proxy.ping()
    }

    @Test("Proxy receives list-changed notifications over the general GET stream")
    func receivesToolsListChanged() async throws {
        let (transport, url) = try await startTransport()
        defer { LoopbackTeardown.run { try? await transport.stop() } }

        let handler = ToolsListChangedCapture()
        let proxy = MCPServerProxy(config: .sse(config: MCPServerSseConfig(url: url)))
        // Exercises the legacy session (Mcp-Session-Id, general GET stream).
        await proxy.setEraPreference(.legacy)
        await proxy.setToolsListChangedHandler(handler)
        defer { LoopbackTeardown.run { await proxy.disconnect() } }

        try await proxy.connect()
        let sessionID = try #require(await proxy.sessionID)
        let sessionUUID = try #require(UUID(uuidString: sessionID))
        let generalStreamReady = await waitForCondition {
            await transport.sessionManager.hasActivePrimaryGeneralConnection(for: sessionUUID)
        }
        #expect(generalStreamReady)
        await transport.broadcastToolsListChanged()

        let delivered = await waitForCondition {
            await handler.count > 0
        }
        #expect(delivered)
    }

    @Test("A default (modern) proxy receives list-changed notifications over subscriptions/listen")
    func receivesToolsListChangedOverListen() async throws {
        let (transport, url) = try await startTransport()
        defer { LoopbackTeardown.run { try? await transport.stop() } }

        let handler = ToolsListChangedCapture()
        let proxy = MCPServerProxy(config: .sse(config: MCPServerSseConfig(url: url)))
        await proxy.setToolsListChangedHandler(handler)
        defer { LoopbackTeardown.run { await proxy.disconnect() } }

        try await proxy.connect()
        #expect(await proxy.negotiatedEra == .modern)
        #expect(await proxy.sessionID == nil)

        // Broadcast until the listen stream is up and delivers one.
        let delivered = await waitForCondition {
            await transport.broadcastToolsListChanged()
            return await handler.count > 0
        }
        #expect(delivered)
    }

    @Test("Tool call after the server forgets the session throws sessionInvalidated and keeps the session ID")
    func sessionInvalidationSurfacesTypedError() async throws {
        let (transport, url) = try await startTransport()
        defer { LoopbackTeardown.run { try? await transport.stop() } }

        let proxy = MCPServerProxy(config: .sse(config: MCPServerSseConfig(url: url)))
        // Exercises the legacy session (Mcp-Session-Id, general GET stream).
        await proxy.setEraPreference(.legacy)
        defer { LoopbackTeardown.run { await proxy.disconnect() } }

        try await proxy.connect()
        let sessionID = try #require(await proxy.sessionID)
        let sessionUUID = try #require(UUID(uuidString: sessionID))

        // Simulate a server restart wiping its in-memory session table: the
        // session UUID the client still holds is no longer known to the server.
        await transport.sessionManager.removeSession(id: sessionUUID)

        // A subsequent request must surface a typed `.sessionInvalidated` error
        // rather than spinning or returning a generic communication error. (#125)
        do {
            try await proxy.ping()
            Issue.record("Expected ping to throw after the session was invalidated")
        } catch let error as MCPServerProxyError {
            guard case .sessionInvalidated = error else {
                Issue.record("Expected .sessionInvalidated, got \(error)")
                return
            }
        }

        // The 404 must NOT have wiped the stale-but-present session ID, so the
        // header keeps being attached and the application retains the context it
        // needs to decide how to reconnect.
        let retainedSessionID = await proxy.sessionID
        #expect(retainedSessionID == sessionID)
    }

    @Test("Reconnecting the same proxy after invalidation establishes a fresh session")
    func reconnectAfterInvalidationEstablishesFreshSession() async throws {
        let (transport, url) = try await startTransport()
        defer { LoopbackTeardown.run { try? await transport.stop() } }

        let proxy = MCPServerProxy(config: .sse(config: MCPServerSseConfig(url: url)))
        // Exercises the legacy session (Mcp-Session-Id, general GET stream).
        await proxy.setEraPreference(.legacy)
        defer { LoopbackTeardown.run { await proxy.disconnect() } }

        try await proxy.connect()
        let firstSession = try #require(await proxy.sessionID)
        let firstUUID = try #require(UUID(uuidString: firstSession))

        // Simulate a server restart wiping its in-memory session table.
        await transport.sessionManager.removeSession(id: firstUUID)

        // Following the `.sessionInvalidated` guidance, reconnect the SAME proxy.
        // The stale session ID must not leak onto the initialize POST (the server
        // would reject it as unknown); the server must issue a fresh session. (#125)
        try await proxy.connect()
        let secondSession = try #require(await proxy.sessionID)
        #expect(secondSession != firstSession)

        // The reconnected proxy is fully functional against the new session.
        try await proxy.ping()
        let tools = try await proxy.listTools()
        #expect(!tools.isEmpty)
    }

    /// Async-condition sibling of `HTTPTransportTestHelpers.waitForCondition`; the
    /// generous deadline is a failure bound, not a wait (returns as soon as the
    /// condition holds) — sized for loaded CI runners racing real localhost I/O.
    private func waitForCondition(
        timeoutNanoseconds: UInt64 = 15_000_000_000,
        pollNanoseconds: UInt64 = 50_000_000,
        _ condition: @escaping @Sendable () async -> Bool
    ) async -> Bool {
        let deadline = DispatchTime.now().uptimeNanoseconds + timeoutNanoseconds
        while DispatchTime.now().uptimeNanoseconds < deadline {
            if await condition() {
                return true
            }
            try? await Task.sleep(nanoseconds: pollNanoseconds)
        }
        return await condition()
    }
}

extension MCPServerProxyStreamableHTTPTests {
    @Test("Cancelling an in-flight HTTP tool call throws CancellationError", .timeLimit(.minutes(1)))
    func cancellationTerminatesInFlightRequest() async throws {
        let server = HeldToolServer()
        let (transport, url) = try await startTransport(server: server)
        defer { LoopbackTeardown.run { try? await transport.stop() } }
        defer { LoopbackTeardown.run { await server.release() } }

        let proxy = MCPServerProxy(config: .sse(config: MCPServerSseConfig(url: url)))
        defer { LoopbackTeardown.run { await proxy.disconnect() } }
        try await proxy.connect()

        let call = Task { try await proxy.callToolResult("waitForRelease") }
        let reachedServer = await waitForCondition { await server.pendingCount > 0 }
        #expect(reachedServer)
        call.cancel()
        await #expect(throws: CancellationError.self) {
            _ = try await call.value
        }
        // Cancelling one caller must leave the connection usable.
        try await proxy.ping()
    }
}

private actor ToolsListChangedCapture: MCPServerProxyToolsListChangedHandling {
    private(set) var count = 0

    func mcpServerProxyToolsListDidChange(_ proxy: MCPServerProxy) async {
        count += 1
    }
}
#endif
