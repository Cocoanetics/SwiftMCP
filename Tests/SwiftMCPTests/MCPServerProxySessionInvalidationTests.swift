#if Client && canImport(Darwin)
import Foundation
import Testing
@testable import SwiftMCP

@Suite("MCPServerProxy session invalidation", .timeLimit(.minutes(1)))
struct MCPServerProxySessionInvalidationTests {
    private struct Fixture {
        let stub: HTTPGeneralSSEStub
        let proxy: MCPServerProxy
        let recorder: InvalidationRecorder
    }

    private func fixture() async throws -> Fixture {
        let stub = HTTPGeneralSSEStub(delay: 0)
        let proxy = MCPServerProxy(config: .sse(config: MCPServerSseConfig(url: stub.url)))
        await proxy.useLegacyHTTPForTesting(stub.session)
        let recorder = InvalidationRecorder()
        await proxy.setSessionInvalidationHandler(recorder)
        try await proxy.connect()
        return Fixture(stub: stub, proxy: proxy, recorder: recorder)
    }

    @Test("An idle open general stream reports the ended session without a call")
    func idleStream() async throws {
        let fixture = try await fixture()
        let (stub, proxy) = (fixture.stub, fixture.proxy)
        let recorder = fixture.recorder
        defer { LoopbackTeardown.run { await proxy.disconnect(); stub.unregister() } }
        stub.invalidateSession()
        let delivered = await HTTPTransportTestHelpers.waitForCondition { recorder.count == 1 }
        #expect(delivered)
        #expect(await proxy.isSessionInvalidated)
        #expect(!stub.requestOrder.contains("tools/call"))
    }

    @Test("Two in-flight tool calls report one invalidation, with readable state for a late handler")
    func concurrentCalls() async throws {
        let fixture = try await fixture()
        let (stub, proxy) = (fixture.stub, fixture.proxy)
        let recorder = fixture.recorder
        defer { LoopbackTeardown.run { await proxy.disconnect(); stub.unregister() } }
        stub.invalidateSession(holdPOSTs: true, closeStream: false)
        let first = Task { try await proxy.callTool("first") }
        let second = Task { try await proxy.callTool("second") }
        let arrived = await HTTPTransportTestHelpers.waitForCondition { stub.pendingRejections == 2 }
        #expect(arrived)
        stub.releaseRejections()
        await #expect { try await first.value } throws: { isSessionInvalidation($0) }
        await #expect { try await second.value } throws: { isSessionInvalidation($0) }
        let delivered = await HTTPTransportTestHelpers.waitForCondition { recorder.count == 1 }
        #expect(delivered)
        #expect(await proxy.isSessionInvalidated)
        await proxy.setSessionInvalidationHandler(nil)
        #expect(await proxy.isSessionInvalidated)
        #expect(recorder.count == 1)
    }

    @Test("A late old POST and a retired stream cannot invalidate a new connection")
    func staleConnection() async throws {
        let fixture = try await fixture()
        let (stub, proxy) = (fixture.stub, fixture.proxy)
        let recorder = fixture.recorder
        defer { LoopbackTeardown.run { await proxy.disconnect(); stub.unregister() } }
        let oldGeneration = await proxy.streamGeneration
        stub.invalidateSession(holdPOSTs: true, closeStream: false)
        let call = Task { try await proxy.callTool("old") }
        let arrived = await HTTPTransportTestHelpers.waitForCondition { stub.pendingRejections == 1 }
        #expect(arrived)
        try await proxy.connect()
        stub.releaseRejections()
        await #expect { try await call.value } throws: { isSessionInvalidation($0) }
        await proxy.handleStreamTermination(MCPServerProxyError.sessionInvalidated, generation: oldGeneration)
        #expect(recorder.count == 0)
        #expect(await !proxy.isSessionInvalidated)
        try await proxy.ping()
    }

    @Test("Local disconnect and a failed connect do not notify")
    func localDisconnectAndFailedConnect() async throws {
        let fixture = try await fixture()
        let (stub, proxy) = (fixture.stub, fixture.proxy)
        let recorder = fixture.recorder
        defer { stub.unregister() }
        let generation = await proxy.streamGeneration
        await proxy.disconnect()
        await proxy.handleStreamTermination(MCPServerProxyError.sessionInvalidated, generation: generation)
        #expect(await !proxy.isSessionInvalidated)
        #expect(recorder.count == 0)

        let failing = HTTPGeneralSSEStub(outcome: .status(404), delay: 0)
        let failedProxy = MCPServerProxy(config: .sse(config: MCPServerSseConfig(url: failing.url)))
        await failedProxy.useLegacyHTTPForTesting(failing.session)
        await failedProxy.setSessionInvalidationHandler(recorder)
        defer { LoopbackTeardown.run { await failedProxy.disconnect(); failing.unregister() } }
        await #expect { try await failedProxy.connect() } throws: { isSessionInvalidation($0) }
        #expect(await !failedProxy.isSessionInvalidated)
        #expect(recorder.count == 0)
    }

    @Test("Invalidation during subscription replay fails connect without notifying, and can be retried")
    func invalidationDuringReplay() async throws {
        let fixture = try await fixture()
        let (stub, proxy) = (fixture.stub, fixture.proxy)
        let recorder = fixture.recorder
        defer { LoopbackTeardown.run { await proxy.disconnect(); stub.unregister() } }
        let uri = URL(string: "test://replay-failure")!
        try await proxy.subscribeResource(uri: uri)
        stub.invalidateOnNextSubscription()

        await #expect { try await proxy.connect() } throws: { isSessionInvalidation($0) }
        #expect(stub.requestOrder == ["initialize", "GET", "GET answered", "resources/subscribe"])
        #expect(await proxy.connectedSessionGeneration == nil)
        #expect(await !proxy.isSessionInvalidated)
        #expect(recorder.count == 0)

        try await proxy.connect()
        try await proxy.ping()
        #expect(await proxy.connectedSessionGeneration != nil)
        #expect(stub.requestOrder.filter { $0 == "resources/subscribe" }.count == 2)
        #expect(recorder.count == 0)
    }

    @Test("The handler can reconnect immediately and replay resource subscriptions")
    func handlerReconnects() async throws {
        let fixture = try await fixture()
        let (stub, proxy) = (fixture.stub, fixture.proxy)
        defer { LoopbackTeardown.run { await proxy.disconnect(); stub.unregister() } }
        let uri = URL(string: "test://reconnect")!
        try await proxy.subscribeResource(uri: uri)
        let recorder = InvalidationRecorder(reconnect: true)
        await proxy.setSessionInvalidationHandler(recorder)
        stub.invalidateSessionAndBroadcastOnNextSubscription(uri: uri)
        let reconnected = await HTTPTransportTestHelpers.waitForCondition { recorder.reconnected }
        #expect(reconnected)
        #expect(await !proxy.isSessionInvalidated)
        #expect(stub.requestOrder.contains("resources/subscribe"))
        #expect(recorder.count == 1)
    }
}

private func isSessionInvalidation(_ error: Error) -> Bool {
    if case MCPServerProxyError.sessionInvalidated = error { return true }
    return false
}

private final class InvalidationRecorder: @unchecked Sendable, MCPServerProxySessionInvalidationHandler {
    private let lock = NSLock()
    private var calls = 0
    private var didReconnect = false
    var count: Int { lock.withLock { calls } }
    var reconnected: Bool { lock.withLock { didReconnect } }
    let reconnect: Bool

    init(reconnect: Bool = false) { self.reconnect = reconnect }

    func mcpServerProxySessionInvalidated(_ proxy: MCPServerProxy) async {
        lock.withLock { calls += 1 }
        if reconnect {
            do {
                try await proxy.connect()
                lock.withLock { didReconnect = true }
            } catch {
                Issue.record("Handler reconnect failed: \(error)")
            }
        }
    }
}
#endif
