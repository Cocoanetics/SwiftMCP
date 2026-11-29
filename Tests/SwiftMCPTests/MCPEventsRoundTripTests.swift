#if Client && Server
import Foundation
import Testing
@testable import SwiftMCP

actor HeartbeatGate {
    private var stopped = false
    private var sleepers: [UUID: CheckedContinuation<Void, Error>] = [:]
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private(set) var requested: [TimeInterval] = []

    func sleep(_ interval: TimeInterval) async throws {
        let id = UUID()
        let hold = stopped
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                sleepers[id] = continuation
                guard !hold else { return }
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
    func stop() { stopped = true }
    func fire() {
        guard !stopped else { return }
        let parked = sleepers
        sleepers = [:]
        parked.values.forEach { $0.resume() }
    }
    func waitForSleepers(_ count: Int) async {
        while sleepers.count < count {
            await withCheckedContinuation { waiters.append($0) }
        }
    }
}

private final class ManualWait: @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [Int] = []
    private var waiters: [Int: CheckedContinuation<Void, Error>] = [:]
    private var parkedWaiters: [CheckedContinuation<Void, Never>] = []

    var durations: [Int] { lock.withLock { calls } }

    func sleep(_ milliseconds: Int) async throws {
        let call = Call()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let (cancelled, parked) = lock.withLock { () -> (Bool, [CheckedContinuation<Void, Never>]) in
                    calls.append(milliseconds)
                    call.index = calls.count
                    if call.cancelled { return (true, []) }
                    waiters[calls.count] = continuation
                    let parked = parkedWaiters
                    parkedWaiters = []
                    return (false, parked)
                }
                parked.forEach { $0.resume() }
                if cancelled { continuation.resume(throwing: CancellationError()) }
            }
        } onCancel: {
            let waiter: CheckedContinuation<Void, Error>? = lock.withLock {
                call.cancelled = true
                return call.index.flatMap { waiters.removeValue(forKey: $0) }
            }
            waiter?.resume(throwing: CancellationError())
        }
    }

    func waitUntilParked(_ count: Int) async {
        while true {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let ready = lock.withLock { () -> Bool in
                    if calls.count >= count, waiters[calls.count] != nil { return true }
                    parkedWaiters.append(continuation)
                    return false
                }
                if ready { continuation.resume() }
            }
            if lock.withLock({ calls.count >= count && waiters[calls.count] != nil }) { return }
        }
    }

    @discardableResult
    func fire() -> Int {
        let fired = lock.withLock { () -> [CheckedContinuation<Void, Error>] in
            defer { waiters = [:] }
            return Array(waiters.values)
        }
        fired.forEach { $0.resume() }
        return fired.count
    }

    private final class Call: @unchecked Sendable {
        var index: Int?
        var cancelled = false
    }
}

@MCPServer(name: "EventsRoundTripServer", version: "1.0")
actor EventsRoundTripServer {
    nonisolated let replay: MCPRingBufferEventLog
    nonisolated let heartbeats: HeartbeatGate

    init(capacity: Int = 32) {
        self.replay = MCPRingBufferEventLog(capacity: capacity, retention: 3600)
        self.heartbeats = HeartbeatGate()
    }

    nonisolated var eventLog: any MCPEventLog { replay }

    nonisolated var eventStreamConfiguration: MCPEventStreamConfiguration {
        let heartbeats = heartbeats
        return MCPEventStreamConfiguration(
            defaultHeartbeat: 30, minHeartbeat: 10, maxHeartbeat: 60,
            sleep: { try await heartbeats.sleep($0) }
        )
    }

    /// A build finished.
    /// - Parameter project: Only builds of this project.
    @MCPEvent(delivery: ["poll", "push", "webhook"])
    func buildFinished(project: String? = nil) -> String { "" }

    /// A deployment finished.
    @MCPEvent(delivery: ["webhook"])
    func deployed() -> String { "" }
}

enum RoundTripLink: String, CaseIterable, Sendable {
    case stdio
    case http
}

private struct RoundTripSession {
    let server: EventsRoundTripServer
    let proxy: MCPServerProxy
    let http: HTTPSSETransport?

    static func open(_ link: RoundTripLink, capacity: Int = 32) async throws -> Self {
        let server = EventsRoundTripServer(capacity: capacity)
        switch link {
        case .stdio:
            let proxy = MCPServerProxy(config: .stdioHandles(server: server))
            try await connect(proxy)
            return Self(server: server, proxy: proxy, http: nil)
        case .http:
            let transport = HTTPSSETransport(server: server, host: "127.0.0.1", port: 0)
            try await transport.start()
            let url = try #require(URL(string: "http://127.0.0.1:\(transport.port)/mcp"))
            let proxy = MCPServerProxy(config: .sse(config: MCPServerSseConfig(url: url)))
            try await connect(proxy)
            return Self(server: server, proxy: proxy, http: transport)
        }
    }

    func close() async {
        await proxy.disconnect()
        try? await http?.stop()
    }

    private static func connect(_ proxy: MCPServerProxy) async throws {
        await proxy.setEraPreference(.modern)
        await proxy.setMeta(["accessToken": .string("alice")])
        try await proxy.connect()
    }
}

private func holdingReconnect() -> MCPEventStreamReconnect {
    MCPEventStreamReconnect(
        initialDelayMs: 0, maximumDelayMs: 0,
        sleep: { _ in },
        watchdogSleep: { try await ManualWait().sleep($0) },
        jitter: { _ in 0 }
    )
}

private final class LiveStream: @unchecked Sendable {
    private var iterator: AsyncStream<EventStreamElement>.AsyncIterator
    private let consumer: Task<Void, Error>

    static func start(
        _ stream: AsyncThrowingStream<EventStreamElement, Error>
    ) -> LiveStream {
        let (received, signal) = AsyncStream<EventStreamElement>.makeStream()
        let consumer = Task {
            defer { signal.finish() }
            for try await element in stream {
                signal.yield(element)
            }
        }
        return LiveStream(consumer: consumer, iterator: received.makeAsyncIterator())
    }

    private init(consumer: Task<Void, Error>, iterator: AsyncStream<EventStreamElement>.AsyncIterator) {
        self.consumer = consumer
        self.iterator = iterator
    }

    func next() async throws -> EventStreamElement {
        try #require(await iterator.next())
    }
    func stop() async {
        consumer.cancel()
        _ = try? await consumer.value
    }
}
private func expectActive(_ element: EventStreamElement, truncated: Bool) {
    guard case .active(_, let gap, _) = element else {
        Issue.record("expected active, got \(element)")
        return
    }
    #expect(gap == truncated)
}
private func expectEvent(_ element: EventStreamElement, id: String) throws -> String? {
    guard case .event(let occurrence) = element else {
        Issue.record("expected event \(id), got \(element)")
        return nil
    }
    #expect(occurrence.eventId == id)
    return occurrence.cursor
}
private func expectUnsupported(mode: String, _ body: () async throws -> Void) async {
    do {
        try await body()
        Issue.record("expected unsupported \(mode)")
    } catch MCPServerProxyError.unsupported(let feature, let value) {
        #expect(feature == "deliveryMode")
        #expect(value == .string(mode))
    } catch {
        Issue.record("expected unsupported \(mode), got \(error)")
    }
}
@Suite("MCPEvent: poll and push round trip", .loopbackShared, .timeLimit(.minutes(1)))
struct MCPEventsRoundTripTests {
    @Test(
        "Poll returns an emitted occurrence, then exactly the later ones from the stored cursor",
        arguments: RoundTripLink.allCases
    )
    func pollResumesFromCursor(_ link: RoundTripLink) async throws {
        let session = try await RoundTripSession.open(link)
        defer { LoopbackTeardown.run { await session.close() } }

        let start = try await session.proxy.pollEvents(name: "buildFinished")
        #expect(start.events.isEmpty)
        let origin = try #require(start.cursor)
        try await session.server.emit("buildFinished", "one", eventId: "e1")

        let first = try await session.proxy.pollEvents(name: "buildFinished", cursor: origin)
        #expect(first.events.map(\.eventId) == ["e1"])
        #expect(first.truncated == false)
        let stored = try #require(first.cursor)

        try await session.server.emit("buildFinished", "two", eventId: "e2")
        try await session.server.emit("buildFinished", "three", eventId: "e3")
        let second = try await session.proxy.pollEvents(name: "buildFinished", cursor: stored)
        #expect(second.events.map(\.eventId) == ["e2", "e3"])
        #expect(second.truncated == false)
    }

    @Test(
        "Push delivers a live occurrence, then the ones emitted while the stream was down",
        arguments: RoundTripLink.allCases
    )
    func pushResumesFromCursor(_ link: RoundTripLink) async throws {
        let session = try await RoundTripSession.open(link)
        defer { LoopbackTeardown.run { await session.close() } }
        let live = LiveStream.start(session.proxy.streamEvents(
            name: "buildFinished", reconnect: holdingReconnect()
        ))
        defer { LoopbackTeardown.run { await live.stop() } }

        expectActive(try await live.next(), truncated: false)
        try await session.server.emit("buildFinished", "one", eventId: "e1")
        let cursor = try #require(try expectEvent(try await live.next(), id: "e1"))
        await live.stop()
        let cleared = await EventStreamTestWire.eventually {
            await session.server.eventStreamRegistry.streamIDs.isEmpty
        }
        #expect(cleared)

        try await session.server.emit("buildFinished", "two", eventId: "e2")
        try await session.server.emit("buildFinished", "three", eventId: "e3")
        let resumed = LiveStream.start(session.proxy.streamEvents(
            name: "buildFinished", cursor: cursor, reconnect: holdingReconnect()
        ))
        defer { LoopbackTeardown.run { await resumed.stop() } }
        expectActive(try await resumed.next(), truncated: false)
        _ = try expectEvent(try await resumed.next(), id: "e2")
        _ = try expectEvent(try await resumed.next(), id: "e3")
    }

    @Test(
        "A cursor older than the ring reports truncated and the occurrences still retained",
        arguments: RoundTripLink.allCases
    )
    func gapReportsTruncated(_ link: RoundTripLink) async throws {
        let session = try await RoundTripSession.open(link, capacity: 2)
        defer { LoopbackTeardown.run { await session.close() } }
        let origin = try #require(try await session.proxy.pollEvents(name: "buildFinished").cursor)
        try await session.server.emit("buildFinished", "one", eventId: "e1")
        let stored = try #require(
            try await session.proxy.pollEvents(name: "buildFinished", cursor: origin).cursor
        )
        // Capacity 2. e2, e3 and e4 push e1 and then e2 out of the ring.
        for (id, payload) in [("e2", "two"), ("e3", "three"), ("e4", "four")] {
            try await session.server.emit("buildFinished", payload, eventId: id)
        }

        let page = try await session.proxy.pollEvents(name: "buildFinished", cursor: stored)
        #expect(page.truncated == true)
        #expect(page.events.map(\.eventId) == ["e3", "e4"])

        let stream = LiveStream.start(session.proxy.streamEvents(
            name: "buildFinished", cursor: stored, reconnect: holdingReconnect()
        ))
        defer { LoopbackTeardown.run { await stream.stop() } }
        expectActive(try await stream.next(), truncated: true)
        _ = try expectEvent(try await stream.next(), id: "e3")
        _ = try expectEvent(try await stream.next(), id: "e4")
    }

    @Test(
        "Stopping heartbeats makes the client reconnect after three heartbeat intervals",
        arguments: RoundTripLink.allCases
    )
    func heartbeatTimeoutReconnects(_ link: RoundTripLink) async throws {
        let session = try await RoundTripSession.open(link)
        defer { LoopbackTeardown.run { await session.close() } }
        let watchdog = ManualWait()
        let reconnect = MCPEventStreamReconnect(
            initialDelayMs: 0, maximumDelayMs: 0,
            sleep: { _ in },
            watchdogSleep: { try await watchdog.sleep($0) },
            jitter: { _ in 0 }
        )
        let stream = LiveStream.start(session.proxy.streamEvents(
            name: "buildFinished", heartbeatMs: 15_000, reconnect: reconnect
        ))
        defer { LoopbackTeardown.run { await stream.stop() } }

        guard case .active(_, let truncated, let granted) = try await stream.next() else {
            Issue.record("expected active")
            return
        }
        #expect(truncated == false)
        #expect(granted == 15_000)
        await session.server.heartbeats.waitForSleepers(1)
        #expect(await session.server.heartbeats.requested == [15])
        await session.server.heartbeats.fire()
        guard case .heartbeat(let cursor) = try await stream.next() else {
            Issue.record("expected a heartbeat")
            return
        }

        await session.server.heartbeats.stop()
        await watchdog.waitUntilParked(2)
        #expect(watchdog.durations == [45_000, 45_000])
        #expect(watchdog.fire() == 1)

        guard case .active(let resumed, let gap, let heartbeat) = try await stream.next() else {
            Issue.record("expected the reconnected stream")
            return
        }
        #expect(resumed == cursor)
        #expect(gap == false)
        #expect(heartbeat == 15_000)
    }

    @Test(
        "A webhook-only event fails poll and push with the typed Unsupported error",
        arguments: RoundTripLink.allCases
    )
    func restrictedEventIsUnsupported(_ link: RoundTripLink) async throws {
        let session = try await RoundTripSession.open(link)
        defer { LoopbackTeardown.run { await session.close() } }
        await expectUnsupported(mode: "poll") {
            _ = try await session.proxy.pollEvents(name: "deployed")
        }
        await expectUnsupported(mode: "push") {
            for try await _ in session.proxy.streamEvents(name: "deployed", reconnect: .disabled) {}
        }
    }
}
#endif
