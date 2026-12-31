#if Client
import Foundation
import Testing
@testable import SwiftMCP

/// Shared by the Client teardown suites, including builds without Server.
func waitForProxyTeardownCondition(
    timeoutNanoseconds: UInt64 = 5_000_000_000,
    _ condition: @escaping @Sendable () async -> Bool
) async -> Bool {
    let deadline = DispatchTime.now().uptimeNanoseconds + timeoutNanoseconds
    while DispatchTime.now().uptimeNanoseconds < deadline {
        if await condition() { return true }
        do { try await Task.sleep(nanoseconds: 10_000_000) } catch { return false }
    }
    return await condition()
}

@MCPServer(name: "Shutdown", version: "1")
private actor ShutdownServer {
    var started = false
    var ended = false
    var cancelled = false
    var parked: CheckedContinuation<Void, Never>?
    var proxy: MCPServerProxy?
    var released = false

    func setProxy(_ proxy: MCPServerProxy?) { self.proxy = proxy }

    /// Sleeps until cancellation and records completion.
    @MCPTool
    func cooperative() async {
        started = true
        do { try await Task.sleep(nanoseconds: 600_000_000_000) } catch { cancelled = true }
        ended = true
    }

    /// Waits for an explicit release, ignoring cancellation.
    @MCPTool
    func stubborn() async {
        started = true
        if !released { await withCheckedContinuation { parked = $0 } }
        cancelled = Task.isCancelled
        ended = true
    }

    /// Disconnects its own proxy from the handler.
    @MCPTool
    func selfDisconnect() async {
        started = true
        await proxy?.disconnect()
        cancelled = Task.isCancelled
        ended = true
    }

    /// Disconnects its own proxy from a detached task.
    @MCPTool
    func detachedSelfDisconnect() async {
        started = true
        let proxy = self.proxy
        await Task.detached { await proxy?.disconnect() }.value
        cancelled = Task.isCancelled
        ended = true
    }

    func release() { released = true; parked?.resume(); parked = nil }
}

private extension MCPServerProxy {
    func shutdownGrace(_ value: TimeInterval) { inProcessShutdownGrace = value }
    var retiringCount: Int { retiringLoopbacks.count }
}

struct InProcessLoopbackShutdownTests {
    @Test(.timeLimit(.minutes(1)))
    func cooperativeHandlerEndsBeforeReturn() async throws {
        let server = ShutdownServer()
        let proxy = MCPServerProxy(config: .stdioHandles(server: server))
        try await proxy.connect()
        let call = Task { try? await proxy.callTool("cooperative") }
        let started = await waitForProxyTeardownCondition { await server.started }
        #expect(started)
        await proxy.disconnect()
        #expect(await server.cancelled)
        #expect(await server.ended)
        _ = await call.value
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func boundedAndConcurrentShutdown(earlyCancellation: Bool) async throws {
        let server = ShutdownServer()
        let proxy = MCPServerProxy(config: .stdioHandles(server: server))
        await proxy.shutdownGrace(0.3)
        try await proxy.connect()
        let call = Task { try? await proxy.callTool("stubborn") }
        let started = await waitForProxyTeardownCondition { await server.started }
        #expect(started)
        let begin = DispatchTime.now().uptimeNanoseconds
        let first = Task {
            if earlyCancellation { withUnsafeCurrentTask { $0?.cancel() } }
            await proxy.disconnect()
        }
        let retiring = await waitForProxyTeardownCondition { await proxy.retiringCount == 1 }
        #expect(retiring)
        if earlyCancellation {
            await first.value
            #expect(await proxy.retiringCount == 1, "A cancelled waiter must preserve the shared drain")
        }
        async let second: Void = proxy.disconnect()
        await first.value
        await second
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - begin) / 1_000_000_000
        #expect(elapsed >= 0.25)
        #expect(elapsed < 3)
        #expect(await proxy.retiringCount == 0)
        #expect(await server.ended == false)
        // Always release directly, even when an expectation failed.
        await server.release()
        _ = await call.value
        let ended = await waitForProxyTeardownCondition { await server.ended }
        #expect(ended)
    }

    @Test(.timeLimit(.minutes(1)))
    func selfDisconnectReturnsEarly() async throws {
        let server = ShutdownServer()
        let proxy = MCPServerProxy(config: .stdioHandles(server: server))
        await server.setProxy(proxy)
        try await proxy.connect()
        let begin = DispatchTime.now().uptimeNanoseconds
        _ = try? await proxy.callTool("selfDisconnect")
        let ended = await waitForProxyTeardownCondition { await server.ended }
        #expect(ended)
        #expect(Double(DispatchTime.now().uptimeNanoseconds - begin) / 1_000_000_000 < 3)
        #expect(await server.cancelled)
        await proxy.disconnect()
        await server.setProxy(nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func detachedSelfDisconnectUsesBoundedGrace() async throws {
        let server = ShutdownServer()
        let proxy = MCPServerProxy(config: .stdioHandles(server: server))
        await proxy.shutdownGrace(0.3)
        await server.setProxy(proxy)
        try await proxy.connect()
        let begin = DispatchTime.now().uptimeNanoseconds
        _ = try? await proxy.callTool("detachedSelfDisconnect")
        let ended = await waitForProxyTeardownCondition { await server.ended }
        #expect(ended)
        #expect(Double(DispatchTime.now().uptimeNanoseconds - begin) / 1_000_000_000 >= 0.25)
        #expect(Double(DispatchTime.now().uptimeNanoseconds - begin) / 1_000_000_000 < 3)
        #expect(await server.cancelled)
        await server.setProxy(nil)
        await proxy.disconnect()
    }

    @Test(.timeLimit(.minutes(1)))
    func disconnectRacingRequestRegistration() async throws {
        for _ in 0..<20 {
            let server = ShutdownServer()
            let proxy = MCPServerProxy(config: .stdioHandles(server: server))
            try await proxy.connect()
            let call = Task { try? await proxy.callTool("cooperative") }
            await Task.yield()
            await proxy.disconnect()
            let started = await server.started
            let ended = await server.ended
            #expect(!started || ended)
            _ = await call.value
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func reconnectWhileDrainingKeepsNewConnection() async throws {
        let server = ShutdownServer()
        let proxy = MCPServerProxy(config: .stdioHandles(server: server))
        await proxy.shutdownGrace(0.3)
        try await proxy.connect()
        let call = Task { try? await proxy.callTool("stubborn") }
        let started = await waitForProxyTeardownCondition { await server.started }
        #expect(started)
        let disconnect = Task { await proxy.disconnect() }
        let retiring = await waitForProxyTeardownCondition { await proxy.retiringCount == 1 }
        #expect(retiring)
        do {
            try await proxy.connect()
            _ = try await proxy.listTools()
            await disconnect.value
            _ = try await proxy.listTools()
        } catch { Issue.record(error) }
        await server.release()
        _ = await call.value
        let ended = await waitForProxyTeardownCondition { await server.ended }
        #expect(ended)
        await proxy.disconnect()
    }

    @Test(.timeLimit(.minutes(1)))
    func stoppedBeforeStartRefusesBufferedMessages() async throws {
        let server = ShutdownServer()
        let loopback = InProcessServerLoopback(server: server)
        try loopback.clientTransport.send(.request(id: .integer(1), method: "tools/call", params: .object([
            "name": .string("cooperative"),
            "arguments": .object([:]),
            "_meta": .object([MCPMetaKey.protocolVersion: .string(MCPProtocolVersion.modern)])
        ])))
        let stopped = await loopback.stop()
        #expect(stopped.quiet)
        loopback.start()
        let repeated = await loopback.stop()
        #expect(repeated.quiet)
        #expect(await server.started == false)
    }

    @Test(.timeLimit(.minutes(1)))
    func admissionStaysClosedAcrossStartStopRace() async {
        for _ in 0..<20 {
            let loopback = InProcessServerLoopback(server: ShutdownServer(), shutdownGrace: 0.3)
            async let stop = loopback.stop()
            loopback.start()
            _ = await stop
            loopback.start()
            let result = await loopback.stop()
            #expect(result.quiet)
            #expect(throws: Error.self) {
                try loopback.clientTransport.send(.notification(method: "after-stop"))
            }
        }
    }
}
#endif
