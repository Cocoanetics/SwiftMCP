#if Server
import Foundation
import Testing
@testable import SwiftMCP

/// A replay log whose next append can be parked until released.
actor GatedEventLog: MCPEventLog, CancellableWaiting {
    private let log = MCPRingBufferEventLog()
    private var holdNext = false
    private var held: CheckedContinuation<Void, Never>?
    var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]

    func holdNextAppend() { holdNext = true }

    /// Waits until an append is parked, or until the task is cancelled.
    func waitUntilHeld() async {
        while held == nil, !Task.isCancelled {
            await waitForChange()
        }
    }

    /// Lets the parked append go on. If none is parked yet, it passes when it comes.
    func release() {
        holdNext = false
        held?.resume()
        held = nil
    }

    func append(_ occurrence: MCPEventOccurrence, attributes: JSONValue, at date: Date) async throws -> String {
        if holdNext {
            holdNext = false
            await withCheckedContinuation { continuation in
                held = continuation
                notifyWaiters()
            }
        }
        return try await log.append(occurrence, attributes: attributes, at: date)
    }

    func read(
        name: String, after cursor: String?, maxAge: TimeInterval?, limit: Int, now: Date
    ) async throws -> MCPEventLogPage {
        try await log.read(name: name, after: cursor, maxAge: maxAge, limit: limit, now: now)
    }

    func head(name: String) async throws -> String {
        try await log.head(name: name)
    }
}

@MCPServer(name: "GatedLogStreamServer", version: "1.0")
actor GatedLogStreamServer {
    nonisolated let gate = GatedEventLog()

    nonisolated var eventLog: any MCPEventLog { gate }

    /// Something ticked.
    @MCPEvent(delivery: ["push"])
    func tick() -> String { "" }
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}

@Suite("MCPEvent: events/stream ordering, cancellation and close", .timeLimit(.minutes(1)))
struct MCPEventStreamOrderingTests {

    private func summary(_ messages: [JSONRPCMessage]) -> [String] {
        messages.map { message in
            switch message {
            case .response: return "result"
            default:
                if message.method == MCPEventsExtension.Notification.event {
                    return message.params?["eventId"]?.stringValue ?? "?"
                }
                return String(message.method?.split(separator: "/").last ?? "?")
            }
        }
    }

    @Test("Overlapping emits reach a live stream in the order the log assigned their cursors")
    func overlappingEmitsStayOrdered() async throws {
        let server = GatedLogStreamServer()
        let subscription = await server.eventStreamRegistry.register(
            MCPEventStreamSpec(id: .integer(1), run: UUID(), principal: "p", name: "tick", filter: .object([:])),
            capacity: 16
        )

        // The first emit parks inside its log append; the second must not overtake it.
        await server.gate.holdNextAppend()
        let first = Task { try await server.emit("tick", "a", eventId: "a") }
        await server.gate.waitUntilHeld()
        let second = Task { try await server.emit("tick", "b", eventId: "b") }
        for _ in 0..<1_000 { await Task.yield() }
        await server.gate.release()
        _ = try await first.value
        _ = try await second.value

        var iterator = subscription.items.makeAsyncIterator()
        var received: [String] = []
        for _ in 0..<2 {
            if case .event(let record)? = await iterator.next() { received.append(record.occurrence.eventId) }
        }
        #expect(received == ["a", "b"])
    }

    private func runner(
        _ server: StreamTestServer, recorder: StreamSendRecorder, cursor: String? = nil
    ) -> MCPEventStreamRunner {
        MCPEventStreamRunner(
            id: .integer(4),
            params: EventsStreamParams(name: "buildFinished", cursor: cursor),
            payloadSchema: MCPEventMetadata(name: "buildFinished", parameters: [], returnType: String.self)
                .descriptor.payloadSchema,
            principal: "p",
            log: server.eventLog,
            registry: server.eventStreamRegistry,
            configuration: MCPEventStreamConfiguration(sleep: { try await server.clock.sleep($0) }),
            send: { await recorder.record($0) }
        )
    }

    @Test("A stream cancelled mid-replay sends nothing more")
    func cancelledMidReplay() async throws {
        let server = StreamTestServer()
        let start = try await server.eventLog.head(name: "buildFinished")
        for index in 1...3 { try await server.emit("buildFinished", "\(index)", eventId: "e\(index)") }

        let recorder = StreamSendRecorder()
        await recorder.holdNext(MCPEventsExtension.Notification.event)
        let task = Task { await runner(server, recorder: recorder, cursor: start).run() }
        await recorder.waitUntilHeld()   // replaying e1
        task.cancel()
        await recorder.release()

        #expect(await task.value == .cancelled)
        #expect(summary(await recorder.messages) == ["active", "e1"])
        #expect(await server.eventStreamRegistry.streamIDs.isEmpty)
    }

    @Test("Closing the streams returns only once each sent terminated and its final result")
    func closeWaitsForFinalResult() async throws {
        let server = StreamTestServer()
        let recorder = StreamSendRecorder()
        let task = Task { await runner(server, recorder: recorder).run() }
        await recorder.waitForCount(1)   // active

        await recorder.holdNext(MCPEventsExtension.Notification.terminated)
        let closed = Flag()
        let closing = Task {
            await server.closeEventStreams()
            closed.set()
        }
        await recorder.waitUntilHeld()
        for _ in 0..<1_000 { await Task.yield() }
        #expect(!closed.isSet, "close returned before terminated was sent")
        await recorder.release()
        await closing.value

        #expect(summary(await recorder.messages) == ["active", "terminated", "result"])
        #expect(await task.value == .closed)
    }
}
#endif
