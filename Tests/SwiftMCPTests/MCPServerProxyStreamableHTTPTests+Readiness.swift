#if Server && Client
import Foundation
import Testing
@testable import SwiftMCP

#if canImport(Darwin)
extension MCPServerProxyStreamableHTTPTests {
    @Test("Legacy connect waits for the general stream before subscribe, read and one broadcast")
    func legacyConnectWaitsForGeneralStreamBeforeReturning() async throws {
        let stub = HTTPGeneralSSEStub()
        let proxy = MCPServerProxy(config: .sse(config: MCPServerSseConfig(url: stub.url)))
        await proxy.useLegacyHTTPForTesting(stub.session)
        let recorder = PushRecorder()
        await proxy.setResourceNotificationHandler(recorder)
        defer {
            LoopbackTeardown.run {
                await proxy.disconnect()
                stub.unregister()
            }
        }

        try await proxy.connect()
        // This is a snapshot, with no polling: connect itself must await the GET.
        #expect(stub.getAnswered)
        let uri = URL(string: "test://resource/readiness")!
        try await proxy.subscribeResource(uri: uri)
        let contents = try await proxy.readResource(uri: uri)
        #expect(contents.first?.text == "initial")
        try stub.broadcastResourceUpdated(uri: uri)

        let delivered = await HTTPTransportTestHelpers.waitForCondition(timeoutNanoseconds: 15_000_000_000) {
            recorder.count == 1
        }
        #expect(delivered)
        #expect(stub.broadcastCount == 1)
        #expect(stub.requestOrder == [
            "initialize", "GET", "GET answered", "resources/subscribe", "resources/read", "broadcast"
        ])
    }

    @Test("A fresh general GET 404 invalidates legacy connect")
    func legacyConnectThrowsWhenFirstGeneralGETInvalidatesSession() async throws {
        let stub = HTTPGeneralSSEStub(outcome: .status(404), delay: 0.05)
        let proxy = MCPServerProxy(config: .sse(config: MCPServerSseConfig(url: stub.url)))
        await proxy.useLegacyHTTPForTesting(stub.session)
        defer {
            LoopbackTeardown.run {
                await proxy.disconnect()
                stub.unregister()
            }
        }

        await #expect {
            try await proxy.connect()
        } throws: { error in
            guard let error = error as? MCPServerProxyError else { return false }
            if case .sessionInvalidated = error { return true }
            return false
        }
        #expect(stub.getAnswered)
    }

    @Test("An unsupported general GET or transport error completes legacy connect", arguments: [false, true])
    func legacyConnectToleratesUnavailableGeneralGET(transportError: Bool) async throws {
        let outcome: HTTPGeneralSSEStub.GETOutcome = transportError ? .transportError : .status(405)
        let stub = HTTPGeneralSSEStub(outcome: outcome, delay: 0.05)
        let proxy = MCPServerProxy(config: .sse(config: MCPServerSseConfig(url: stub.url)))
        await proxy.useLegacyHTTPForTesting(stub.session)
        defer {
            LoopbackTeardown.run {
                await proxy.disconnect()
                stub.unregister()
            }
        }

        try await proxy.connect()
        #expect(stub.getAnswered)
        try await proxy.ping()
    }

    @Test("Disconnect cancels legacy connect while the general GET is pending")
    func disconnectCancelsPendingGeneralGETReadiness() async throws {
        let stub = HTTPGeneralSSEStub(holdGET: true)
        let proxy = MCPServerProxy(config: .sse(config: MCPServerSseConfig(url: stub.url)))
        await proxy.useLegacyHTTPForTesting(stub.session)
        defer {
            LoopbackTeardown.run {
                await proxy.disconnect()
                stub.unregister()
            }
        }

        let connection = Task { try await proxy.connect() }
        let started = await HTTPTransportTestHelpers.waitForCondition { stub.getStarted }
        #expect(started)
        #expect(!stub.getAnswered)
        await proxy.disconnect()
        stub.releaseGeneralGET()
        await #expect(throws: CancellationError.self) {
            try await connection.value
        }
    }

    @Test("Legacy reconnect attaches the general stream before replaying resource subscriptions")
    func legacyReconnectWaitsForGeneralStreamBeforeReplayingSubscriptions() async throws {
        let stub = HTTPGeneralSSEStub()
        let proxy = MCPServerProxy(config: .sse(config: MCPServerSseConfig(url: stub.url)))
        await proxy.useLegacyHTTPForTesting(stub.session)
        let recorder = PushRecorder()
        await proxy.setResourceNotificationHandler(recorder)
        defer {
            LoopbackTeardown.run {
                await proxy.disconnect()
                stub.unregister()
            }
        }

        try await proxy.connect()
        let uri = URL(string: "test://resource/replayed-readiness")!
        try await proxy.subscribeResource(uri: uri)
        stub.invalidateSessionAndBroadcastOnNextSubscription(uri: uri)
        await #expect {
            try await proxy.ping()
        } throws: { error in
            guard let error = error as? MCPServerProxyError else { return false }
            if case .sessionInvalidated = error { return true }
            return false
        }

        // Keep the recorded subscription, as applications reconnecting after
        // session invalidation do. The stub broadcasts from the replayed POST.
        try await proxy.connect()
        #expect(stub.getAnswered)
        let delivered = await HTTPTransportTestHelpers.waitForCondition(timeoutNanoseconds: 15_000_000_000) {
            recorder.count == 1
        }
        #expect(delivered)
        #expect(stub.broadcastCount == 1)
        let replayOrder = Array(stub.requestOrder.drop(while: { $0 != "initialize" }))
        #expect(replayOrder == [
            "initialize", "GET", "GET answered", "resources/subscribe", "broadcast"
        ])
    }

    @Test("Cancelling legacy connect completes before pending general GET headers arrive")
    func taskCancellationCancelsPendingGeneralGETReadiness() async throws {
        let stub = HTTPGeneralSSEStub(holdGET: true)
        let proxy = MCPServerProxy(config: .sse(config: MCPServerSseConfig(url: stub.url)))
        await proxy.useLegacyHTTPForTesting(stub.session)
        defer {
            LoopbackTeardown.run {
                await proxy.disconnect()
                stub.unregister()
            }
        }

        let completed = HTTPTransportBox(false)
        let connection = Task {
            defer { completed.value = true }
            try await proxy.connect()
        }
        defer { connection.cancel() }
        let started = await HTTPTransportTestHelpers.waitForCondition { stub.getStarted }
        try #require(started)
        connection.cancel()

        let completedBeforeHeaders = await HTTPTransportTestHelpers.waitForCondition(
            timeoutNanoseconds: 3_000_000_000
        ) { completed.value }
        #expect(completedBeforeHeaders)
        #expect(!stub.getAnswered)
        // Release even on failure so a broken implementation cannot keep the
        // test suspended until its ten-second readiness timeout.
        stub.releaseGeneralGET()
        await #expect(throws: CancellationError.self) {
            try await connection.value
        }
    }
}
#endif

extension MCPServerProxyStreamableHTTPTests {
    @Test("A second readiness waiter is cancelled without losing the first waiter")
    func overlappingGeneralReadinessWaitsComplete() async throws {
        let proxy = MCPServerProxy(config: .sse(config: MCPServerSseConfig(url: URL(string: "http://localhost/mcp")!)))
        defer { LoopbackTeardown.run { await proxy.disconnect() } }
        let generation = await proxy.streamGeneration
        let first = Task { try await proxy.waitForGeneralSSE(generation: generation) }
        defer { first.cancel() }
        for _ in 0..<300 {
            if await proxy.generalSSEContinuation != nil { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let firstContinuation = try #require(await proxy.generalSSEContinuation)

        let secondCompleted = HTTPTransportBox(false)
        let second = Task {
            defer { secondCompleted.value = true }
            try await proxy.waitForGeneralSSE(generation: generation)
        }
        defer { second.cancel() }
        let rejectedSecond = await HTTPTransportTestHelpers.waitForCondition(timeoutNanoseconds: 3_000_000_000) {
            secondCompleted.value
        }
        #expect(rejectedSecond)
        // Cancel even on failure to end the second waiter before checking that
        // the first remains registered; old code overwrote and stranded it.
        if !rejectedSecond { second.cancel() }
        await #expect(throws: CancellationError.self) { try await second.value }
        let firstStillRegistered = await proxy.generalSSEContinuation != nil
        #expect(firstStillRegistered)
        if firstStillRegistered {
            await proxy.completeGeneralSSEReadiness(.success(()), generation: generation)
        } else if !rejectedSecond {
            // A failing regression must also release the overwritten waiter.
            firstContinuation.resume()
        }
        try await first.value
    }

    @Test("An already-cancelled readiness wait throws with or without a cached result", arguments: [false, true])
    func alreadyCancelledGeneralReadinessWait(cachedReady: Bool) async throws {
        let proxy = MCPServerProxy(config: .sse(config: MCPServerSseConfig(url: URL(string: "http://localhost/mcp")!)))
        defer { LoopbackTeardown.run { await proxy.disconnect() } }
        let generation = await proxy.streamGeneration
        if cachedReady {
            await proxy.completeGeneralSSEReadiness(.success(()), generation: generation)
        }

        let completed = HTTPTransportBox(false)
        let waiter = Task {
            defer { completed.value = true }
            withUnsafeCurrentTask { $0?.cancel() }
            try await proxy.waitForGeneralSSE(generation: generation)
        }
        defer { waiter.cancel() }
        let completedWithoutHeaders = await HTTPTransportTestHelpers.waitForCondition(
            timeoutNanoseconds: 3_000_000_000
        ) { completed.value }
        #expect(completedWithoutHeaders)
        await proxy.completeGeneralSSEReadiness(.success(()), generation: generation)
        await #expect(throws: CancellationError.self) {
            try await waiter.value
        }
    }

    @Test("A retired general stream cannot complete readiness for a new connection")
    func retiredGeneralStreamCannotCompleteCurrentReadiness() async throws {
        let proxy = MCPServerProxy(config: .sse(config: MCPServerSseConfig(url: URL(string: "http://localhost/mcp")!)))
        defer { LoopbackTeardown.run { await proxy.disconnect() } }
        let oldGeneration = await proxy.streamGeneration
        await proxy.completeGeneralSSEReadiness(.success(()), generation: oldGeneration)
        await proxy.retireStream()
        let generation = await proxy.streamGeneration

        await proxy.completeGeneralSSEReadiness(
            .failure(MCPServerProxyError.sessionInvalidated), generation: oldGeneration
        )
        #expect(await proxy.generalSSEResult == nil)
        await proxy.completeGeneralSSEReadiness(.success(()), generation: generation)
        try await proxy.waitForGeneralSSE(generation: generation)
    }

    @Test("Termination before the general readiness wait preserves its error")
    func generalStreamTerminationBeforeReadinessWait() async throws {
        let proxy = MCPServerProxy(config: .sse(config: MCPServerSseConfig(url: URL(string: "http://localhost/mcp")!)))
        defer { LoopbackTeardown.run { await proxy.disconnect() } }
        let generation = await proxy.streamGeneration
        await proxy.handleStreamTermination(MCPServerProxyError.sessionInvalidated, generation: generation)

        await #expect {
            try await proxy.waitForGeneralSSE(generation: generation)
        } throws: { error in
            guard let error = error as? MCPServerProxyError else { return false }
            if case .sessionInvalidated = error { return true }
            return false
        }
    }
}
#endif
