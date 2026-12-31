#if Client
import Foundation
import Testing
#if Server
import Logging
#endif
@testable import SwiftMCP

private final class TimerLifetime: @unchecked Sendable {
    private let lock = NSLock()
    private var released = false
    var ended: Bool { lock.withLock { released } }
    func end() { lock.withLock { released = true } }
}

private final class TimerToken: Sendable {
    let lifetime: TimerLifetime
    init(_ lifetime: TimerLifetime) { self.lifetime = lifetime }
    deinit { lifetime.end() }
}

private enum TimerInheritance {
    @TaskLocal static var token: TimerToken?
}

private extension MCPServerProxy {
    func beginTimerListen(_ lifetime: TimerLifetime) {
        listenAcknowledgementTimeout = 3_600_000_000_000
        subscribedResourceURIs.insert(URL(string: "timer://resource")!)
        TimerInheritance.$token.withValue(TimerToken(lifetime)) { refreshListenSubscription() }
    }

    var timerWaiterReady: Bool { !listenAcknowledgementWaiters.isEmpty }
    var timersRemoved: Bool { listenAcknowledgementTimers.isEmpty && lineListenTurnTimer == nil }
    func shortTimer() { listenAcknowledgementTimeout = 200_000_000 }
    var timerWaiterCount: Int { listenAcknowledgementWaiters.values.reduce(0) { $0 + $1.count } }
    func acknowledgeTimerListen() {
        listenAcknowledged(.init(method: "notifications/subscriptions/acknowledged", params: .object([
            "notifications": .object([:])
        ])))
    }
}

struct ListenTimerLifetimeTests {
    @Test(.timeLimit(.minutes(1)), arguments: [
        "acknowledged", "cancelled", "superseded", "pendingDisconnect", "acknowledgedDisconnect"
    ])
    func timersEnd(event: String) async throws {
        let fake = FakeLineServer { message in
            guard case .request(let request) = message, request.method == "server/discover" else { return nil }
            return FakeLineServer.ok(request, FakeLineServer.discoverResult([MCPProtocolVersion.modern]))
        }
        let proxy = await makeModernProxy(fake, preference: .modern)
        try await proxy.establishConnection(clientName: "timer", clientVersion: "1")
        let turn = TimerLifetime(), acknowledgement = TimerLifetime()
        await proxy.beginTimerListen(turn)
        let waiter = TimerInheritance.$token.withValue(TimerToken(acknowledgement)) {
            Task { try? await proxy.awaitListenAcknowledgement() }
        }
        let ready = await waitForProxyTeardownCondition {
            await proxy.timerWaiterReady && fake.requests("subscriptions/listen").count == 1
        }
        #expect(ready)
        if event == "acknowledged" || event == "acknowledgedDisconnect" {
            await proxy.acknowledgeTimerListen()
            let honored = await waiter.value
            #expect(honored != nil)
        }
        if event == "superseded" {
            await proxy.beginTimerListen(TimerLifetime())
            // Release the old turn; the successor must still be sent and acknowledged.
            await proxy.acknowledgeTimerListen()
            let successorSent = await waitForProxyTeardownCondition {
                fake.requests("subscriptions/listen").count == 2
            }
            #expect(successorSent)
            await proxy.acknowledgeTimerListen()
            let honored = await waiter.value
            #expect(honored != nil)
        }
        if event == "cancelled" { await proxy.cancelListenSubscription() }
        if event.contains("Disconnect") { await proxy.disconnect() }
        // Finish the line requests too: the first inherited the turn token.
        for request in fake.requests("subscriptions/listen") { fake.push(FakeLineServer.ok(request, [:])) }
        _ = await waiter.value
        let ended = await waitForProxyTeardownCondition(timeoutNanoseconds: 2_000_000_000) {
            turn.ended && acknowledgement.ended
        }
        #expect(ended, "Both actual timer tasks must end before further teardown")
        #expect(await proxy.timersRemoved)
        await proxy.disconnect()
    }

    @Test(.timeLimit(.minutes(1)))
    func retainedHandleReleasesTaskLocalOnCompletion() async {
        let lifetime = TimerLifetime()
        let task = TimerInheritance.$token.withValue(TimerToken(lifetime)) { Task {} }
        await task.value
        let ended = await waitForProxyTeardownCondition { lifetime.ended }
        #expect(ended)
        withExtendedLifetime(task) { #expect(lifetime.ended) }
    }

    @Test(.timeLimit(.minutes(1)))
    func realTimeoutStillFailsWaiters() async throws {
        let fake = FakeLineServer { message in
            guard case .request(let request) = message, request.method == "server/discover" else { return nil }
            return FakeLineServer.ok(request, FakeLineServer.discoverResult([MCPProtocolVersion.modern]))
        }
        let proxy = await makeModernProxy(fake, preference: .modern)
        try await proxy.establishConnection(clientName: "timer", clientVersion: "1")
        await proxy.beginTimerListen(TimerLifetime())
        await proxy.shortTimer()
        do {
            _ = try await proxy.awaitListenAcknowledgement()
            Issue.record("An unacknowledged listen must time out")
        } catch {
            #expect(String(describing: error).contains("Timed out waiting"))
        }
        await proxy.disconnect()
    }

    @Test(.timeLimit(.minutes(1)))
    func multipleWaitersResumeOnceAndCancelledTimeoutCannotAct() async throws {
        let fake = FakeLineServer { message in
            guard case .request(let request) = message, request.method == "server/discover" else { return nil }
            return FakeLineServer.ok(request, FakeLineServer.discoverResult([MCPProtocolVersion.modern]))
        }
        let proxy = await makeModernProxy(fake, preference: .modern)
        try await proxy.establishConnection(clientName: "timer", clientVersion: "1")
        await proxy.beginTimerListen(TimerLifetime())
        await proxy.shortTimer()
        let waiters = (0..<3).map { _ in Task { try? await proxy.awaitListenAcknowledgement() } }
        let ready = await waitForProxyTeardownCondition {
            await proxy.timerWaiterCount == 3 && fake.requests("subscriptions/listen").count == 1
        }
        #expect(ready)
        await proxy.acknowledgeTimerListen()
        for waiter in waiters { #expect(await waiter.value != nil) }
        try await Task.sleep(nanoseconds: 300_000_000)
        let honored = try await proxy.awaitListenAcknowledgement()
        #expect(honored.resourceSubscriptions.isEmpty)
        await proxy.disconnect()
    }

    #if Server
    @Test(.timeLimit(.minutes(1)), .loopbackShared)
    func httpAcknowledgementTimerEnds() async throws {
        let engine = DelayedListenAcknowledgementEngine()
        let adapter = NIOHTTPServerAdapter(engine: engine, logger: Logger(label: "test.timer-lifetime"))
        let port = try await adapter.start()
        let url = try #require(URL(string: "http://127.0.0.1:\(port)/mcp"))
        let proxy = MCPServerProxy(config: .sse(config: MCPServerSseConfig(url: url)))
        defer {
            LoopbackTeardown.run {
                await engine.firstListen.release()
                await proxy.disconnect()
                try? await adapter.shutdown()
            }
        }
        await proxy.setEraPreference(.modern)
        try await proxy.connect()
        await proxy.beginTimerListen(TimerLifetime())
        let lifetime = TimerLifetime()
        let waiter = TimerInheritance.$token.withValue(TimerToken(lifetime)) {
            Task { try? await proxy.awaitListenAcknowledgement() }
        }
        let ready = await waitForProxyTeardownCondition {
            await proxy.timerWaiterReady && engine.listenCount == 1
        }
        #expect(ready)
        await engine.firstListen.release()
        #expect(await waiter.value != nil)
        let ended = await waitForProxyTeardownCondition(timeoutNanoseconds: 2_000_000_000) {
            lifetime.ended
        }
        #expect(ended, "HTTP acknowledgement must end its timer while the subscription stays open")
        #expect(await proxy.timersRemoved)
    }
    #endif
}
#endif
