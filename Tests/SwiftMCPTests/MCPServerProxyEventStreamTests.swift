#if Client
import Foundation
import Testing
@testable import SwiftMCP

private typealias Note = MCPEventsExtension.Notification

@Suite("MCPServerProxy events/stream client")
struct MCPServerProxyEventStreamTests {
    @Test("Two concurrent streams each receive only the notifications carrying their subscription id")
    func demultiplexesConcurrentStreams() async throws {
        let fake = makeStreamServer()
        let proxy = await connectedProxy(fake)

        let first = Task { try await collect(proxy.streamEvents(name: "ci.failed")) }
        let second = Task { try await collect(proxy.streamEvents(name: "deploy.done")) }
        try await eventually { fake.requests("events/stream").count == 2 }
        let ids = Dictionary(uniqueKeysWithValues: fake.requests("events/stream").map {
            ($0.params?["name"]?.stringValue ?? "", $0.id)
        })
        let ciID = try #require(ids["ci.failed"])
        let deployID = try #require(ids["deploy.done"])
        #expect(ciID != deployID)

        fake.push(Self.notification(Note.active, ciID, ["cursor": .string("a1")]))
        fake.push(Self.notification(Note.event, deployID, Self.occurrence("d1", cursor: "b2")))
        fake.push(Self.notification(Note.heartbeat, .string("unknown"), ["cursor": .string("x")]))
        fake.push(Self.notification(Note.event, ciID, Self.occurrence("c1", cursor: "a2")))
        fake.push(Self.finalResult(ciID))
        fake.push(Self.finalResult(deployID))

        let ciElements = try await first.value
        let deployElements = try await second.value
        #expect(ciElements.count == 2)
        #expect(ciElements.first == .active(cursor: "a1", truncated: false, heartbeatMs: nil))
        #expect(Self.eventIDs(ciElements) == ["c1"])
        #expect(Self.eventIDs(deployElements) == ["d1"])
        #expect(deployElements.count == 1)
        await proxy.disconnect()
    }

    @Test("events/error keeps the stream open and truncated is surfaced on active")
    func errorKeepsStreamOpen() async throws {
        let fake = makeStreamServer()
        let proxy = await connectedProxy(fake)

        let consumer = Task { try await collect(proxy.streamEvents(name: "ci.failed", cursor: "c0")) }
        try await eventually { fake.requests("events/stream").count == 1 }
        let id = try #require(fake.requests("events/stream").first).id
        let failure = JSONRPCError(code: -32000, message: "upstream unavailable")

        fake.push(Self.notification(
            Note.active,
            id,
            ["cursor": .string("c5"), "truncated": .bool(true), "heartbeatMs": .integer(30_000)]
        ))
        fake.push(Self.notification(
            Note.error,
            id,
            ["error": .object(["code": .integer(-32000), "message": .string("upstream unavailable")])]
        ))
        fake.push(Self.notification(Note.event, id, Self.occurrence("e1", cursor: "c6")))
        fake.push(Self.finalResult(id))

        let elements = try await consumer.value
        #expect(elements.count == 3)
        #expect(elements.first == .active(cursor: "c5", truncated: true, heartbeatMs: 30_000))
        #expect(elements.dropFirst().first == .error(failure))
        #expect(Self.eventIDs(elements) == ["e1"])
        #expect(fake.requests("events/stream").count == 1)
        #expect(fake.requests("events/stream").first?.params?["cursor"]?.stringValue == "c0")
        await proxy.disconnect()
    }

    @Test("A silent stream is cancelled after 3 x heartbeatMs and re-opened from the last cursor")
    func heartbeatTimeoutReconnects() async throws {
        let fake = makeStreamServer()
        let proxy = await connectedProxy(fake)
        let watchdog = ManualTimer()
        let backoffs = Recorder<Int>()
        let reconnect = MCPEventStreamReconnect(
            initialDelayMs: 200,
            sleep: { backoffs.append($0) },
            watchdogSleep: { try await watchdog.sleep($0) },
            jitter: { _ in 7 }
        )

        var elements = proxy.streamEvents(name: "ci.failed", cursor: "c0", reconnect: reconnect).makeAsyncIterator()
        try await eventually { fake.requests("events/stream").count == 1 }
        let firstID = try #require(fake.requests("events/stream").first).id

        fake.push(Self.notification(
            Note.active, firstID, ["cursor": .string("c1"), "heartbeatMs": .integer(10)]
        ))
        fake.push(Self.notification(Note.event, firstID, Self.occurrence("e1", cursor: "c2")))
        #expect(try await elements.next() == .active(cursor: "c1", truncated: false, heartbeatMs: 10))
        #expect(Self.eventIDs([try #require(try await elements.next())]) == ["e1"])

        // Armed on active, re-armed by the event (which cancelled the first
        // window): expire the current one.
        var armed = watchdog.armed.makeAsyncIterator()
        _ = await armed.next()
        _ = await armed.next()
        #expect(watchdog.fireWaiting() == 1)

        try await eventually { fake.requests("events/stream").count == 2 }
        let retry = try #require(fake.requests("events/stream").last)
        #expect(retry.params?["cursor"]?.stringValue == "c2")
        #expect(retry.id != firstID)
        #expect(watchdog.durations.prefix(2) == [30, 30])
        #expect(backoffs.values == [207])
        let cancelled = fake.notifications("notifications/cancelled")
        #expect(cancelled.map { $0.params?["requestId"] } == [Self.value(firstID)])

        // terminated ends the sequence without another reconnect.
        let reason = JSONRPCError(code: -32602, message: "gone")
        fake.push(Self.notification(Note.heartbeat, firstID, ["cursor": .string("stale")]))
        fake.push(Self.notification(
            Note.terminated,
            retry.id,
            ["error": .object(["code": .integer(-32602), "message": .string("gone")])]
        ))
        #expect(try await elements.next() == .terminated(reason: reason))
        #expect(try await elements.next() == nil)
        #expect(fake.requests("events/stream").count == 2)
        await proxy.disconnect()
    }

    @Test("Without reconnect a silent stream throws")
    func heartbeatTimeoutWithoutReconnectThrows() async throws {
        let fake = makeStreamServer()
        let proxy = await connectedProxy(fake)
        var reconnect = MCPEventStreamReconnect.disabled
        reconnect.watchdogSleep = { _ in }

        let stream = proxy.streamEvents(name: "ci.failed", heartbeatMs: 5, reconnect: reconnect)
        await #expect(throws: MCPServerProxyError.self) {
            for try await _ in stream {}
        }
        #expect(fake.requests("events/stream").count == 1)
        await proxy.disconnect()
    }

    @Test("A JSON-RPC error reply ends the stream with the typed error")
    func errorResponseThrows() async throws {
        let fake = makeModernServer { request in
            FakeLineServer.fail(request, -32026, data: .object(["feature": .string("deliveryMode")]))
        }
        let proxy = await connectedProxy(fake)
        do {
            for try await _ in proxy.streamEvents(name: "ci.failed") {}
            Issue.record("expected unsupported")
        } catch MCPServerProxyError.unsupported(let feature, _) {
            #expect(feature == "deliveryMode")
        }
        await proxy.disconnect()
    }

    @Test("Cancelling the consumer sends notifications/cancelled for the stdio request")
    func cancelSendsNotificationsCancelled() async throws {
        let fake = makeStreamServer()
        let proxy = await connectedProxy(fake)

        let (received, signal) = AsyncStream<EventStreamElement>.makeStream()
        let consumer = Task {
            for try await element in proxy.streamEvents(name: "ci.failed") {
                signal.yield(element)
            }
        }
        try await eventually { fake.requests("events/stream").count == 1 }
        let id = try #require(fake.requests("events/stream").first).id
        fake.push(Self.notification(Note.active, id, ["cursor": .string("c1")]))
        var iterator = received.makeAsyncIterator()
        #expect(await iterator.next() == .active(cursor: "c1", truncated: false, heartbeatMs: nil))

        consumer.cancel()
        try await consumer.value
        try await eventually { !fake.notifications("notifications/cancelled").isEmpty }
        let cancelled = try #require(fake.notifications("notifications/cancelled").first)
        #expect(cancelled.params?["requestId"] == Self.value(id))
        await #expect(proxy.eventStreamRouteCount == 0)
        await proxy.disconnect()
    }

    @Test("A legacy connection rejects events/stream")
    func legacyRejected() async throws {
        let fake = FakeLineServer { message in
            guard case .request(let request) = message else { return nil }
            return request.method == "initialize" ? FakeLineServer.ok(request, FakeLineServer.initializeResult) : nil
        }
        let proxy = await makeModernProxy(fake, preference: .legacy)
        try await proxy.establishConnection(clientName: "t", clientVersion: "1")
        await #expect(throws: MCPServerProxyError.self) {
            for try await _ in proxy.streamEvents(name: "ci.failed") {}
        }
        #expect(fake.requests("events/stream").isEmpty)
        await proxy.disconnect()
    }

    #if canImport(Darwin)
    @Test("Over HTTP notifications on the request's SSE stream are routed, and cancelling aborts the POST")
    func httpCancelAbortsRequest() async throws {
        let stub = HTTPEventStreamStub()
        let proxy = MCPServerProxy(config: .sse(config: MCPServerSseConfig(url: stub.url)))
        await proxy.useModernHTTPForTesting(stub.session)

        let (received, signal) = AsyncStream<EventStreamElement>.makeStream()
        let consumer = Task {
            for try await element in proxy.streamEvents(name: "ci.failed", cursor: "c0") {
                signal.yield(element)
            }
        }
        var iterator = received.makeAsyncIterator()
        #expect(await iterator.next() == .active(cursor: "c1", truncated: false, heartbeatMs: 60_000))
        #expect(Self.eventIDs([try #require(await iterator.next())]) == ["e1"])
        let request = try #require(stub.streamRequests.first)
        #expect(request.params?["cursor"]?.stringValue == "c0")

        consumer.cancel()
        try await consumer.value
        try await eventually { stub.stoppedIDs.contains(request.id) }
        #expect(stub.streamRequests.count == 1)
        await proxy.disconnect()
    }
    #endif

    // MARK: - Helpers

    private func makeStreamServer() -> FakeLineServer {
        // events/stream stays open until a test pushes its notifications and reply.
        makeModernServer { request in
            request.method == MCPEventsExtension.streamMethod ? nil : FakeLineServer.ok(request, [:])
        }
    }

    private func connectedProxy(_ fake: FakeLineServer) async -> MCPServerProxy {
        let proxy = await makeModernProxy(fake, preference: .modern)
        try? await proxy.establishConnection(clientName: "t", clientVersion: "1")
        return proxy
    }

    static func notification(_ method: String, _ id: JSONRPCID, _ params: JSONDictionary = [:]) -> JSONRPCMessage {
        var params = params
        params["_meta"] = .object([MCPMetaKey.subscriptionId: value(id)])
        return .notification(method: method, params: .object(params))
    }

    static func finalResult(_ id: JSONRPCID) -> JSONRPCMessage {
        .response(id: id, result: .object([
            "resultType": .string("complete"),
            "_meta": .object([MCPMetaKey.subscriptionId: value(id)])
        ]))
    }

    static func occurrence(_ eventID: String, cursor: String) -> JSONDictionary {
        [
            "eventId": .string(eventID),
            "name": .string("ci.failed"),
            "timestamp": .string("2026-11-28T12:00:00Z"),
            "data": .object([:]),
            "cursor": .string(cursor)
        ]
    }

    static func value(_ id: JSONRPCID) -> JSONValue {
        switch id {
        case .integer(let value): return .integer(value)
        case .string(let value): return .string(value)
        }
    }

    private static func eventIDs(_ elements: [EventStreamElement]) -> [String] {
        elements.compactMap { element in
            if case .event(let occurrence) = element { return occurrence.eventId }
            return nil
        }
    }
}

private func collect(_ stream: AsyncThrowingStream<EventStreamElement, Error>) async throws -> [EventStreamElement] {
    var elements: [EventStreamElement] = []
    for try await element in stream {
        elements.append(element)
    }
    return elements
}

/// Polls `condition` for up to ten seconds.
private func eventually(_ condition: () -> Bool) async throws {
    for _ in 0..<2000 {
        if condition() { return }
        try await Task.sleep(nanoseconds: 5_000_000)
    }
    Issue.record("condition not met in time")
}

extension FakeLineServer {
    func notifications(_ method: String) -> [JSONRPCMessage.JSONRPCNotificationData] {
        received.compactMap { message in
            if case .notification(let notification) = message, notification.method == method { return notification }
            return nil
        }
    }
}

extension MCPServerProxy {
    var eventStreamRouteCount: Int {
        eventStreamRoutes.count
    }

    /// Puts the proxy in a negotiated modern HTTP state on `session`, skipping
    /// the handshake.
    func useModernHTTPForTesting(_ session: MCPProxyHTTPSession) {
        httpSession = session
        negotiatedEra = .modern
        modernProtocolVersion = MCPProtocolVersion.modern
    }
}

/// A watchdog clock the test expires by hand. Each `sleep` call is announced
/// on ``armed`` once it is waiting (or has been refused because its task was
/// already cancelled); a cancelled call never stays waiting.
private final class ManualTimer: @unchecked Sendable {
    private final class Call: @unchecked Sendable {
        var index: Int?
        var cancelled = false
    }

    private let lock = NSLock()
    private var calls: [Int] = []
    private var waiters: [Int: CheckedContinuation<Void, Error>] = [:]
    private let armedInput: AsyncStream<Int>.Continuation
    let armed: AsyncStream<Int>

    init() {
        (armed, armedInput) = AsyncStream<Int>.makeStream()
    }

    var durations: [Int] {
        lock.withLock { calls }
    }

    func sleep(_ milliseconds: Int) async throws {
        let call = Call()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let (index, cancelled) = lock.withLock {
                    calls.append(milliseconds)
                    call.index = calls.count
                    if !call.cancelled {
                        waiters[calls.count] = continuation
                    }
                    return (calls.count, call.cancelled)
                }
                if cancelled {
                    continuation.resume(throwing: CancellationError())
                }
                armedInput.yield(index)
            }
        } onCancel: {
            let waiter: CheckedContinuation<Void, Error>? = lock.withLock {
                call.cancelled = true
                return call.index.flatMap { waiters.removeValue(forKey: $0) }
            }
            waiter?.resume(throwing: CancellationError())
        }
    }

    /// Expires every waiting call and returns how many there were.
    func fireWaiting() -> Int {
        let fired = lock.withLock {
            defer { waiters = [:] }
            return Array(waiters.values)
        }
        for waiter in fired {
            waiter.resume()
        }
        return fired.count
    }
}

/// Thread-safe append-only log for values captured in `@Sendable` closures.
private final class Recorder<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Value] = []

    func append(_ value: Value) {
        lock.withLock { storage.append(value) }
    }

    var values: [Value] {
        lock.withLock { storage }
    }
}
#endif
