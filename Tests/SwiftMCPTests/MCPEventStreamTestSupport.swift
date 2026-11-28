#if Server
import Foundation
@testable import SwiftMCP

/// A heartbeat clock the test advances by hand: each `sleep` parks until `fire()`.
actor ManualHeartbeatClock {
    private var sleepers: [UUID: CheckedContinuation<Void, Error>] = [:]
    private var waiters: [CheckedContinuation<Void, Never>] = []
    /// Every interval a sleeper asked for, in order.
    private(set) var requested: [TimeInterval] = []

    func sleep(_ interval: TimeInterval) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                sleepers[id] = continuation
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

    /// Waits until at least `count` sleepers are parked.
    func waitForSleepers(_ count: Int) async {
        while sleepers.count < count {
            await withCheckedContinuation { waiters.append($0) }
        }
    }

    /// Ends every parked sleep.
    func fire() {
        let parked = sleepers
        sleepers = [:]
        parked.values.forEach { $0.resume() }
    }
}

@MCPServer(name: "StreamTestServer", version: "1.0")
actor StreamTestServer {
    nonisolated let clock = ManualHeartbeatClock()

    nonisolated var eventStreamConfiguration: MCPEventStreamConfiguration {
        let clock = clock
        return MCPEventStreamConfiguration(
            defaultHeartbeat: 30, minHeartbeat: 10, maxHeartbeat: 60,
            sleep: { try await clock.sleep($0) }
        )
    }

    /// A build finished.
    ///
    /// - Parameter project: Only builds of this project.
    @MCPEvent(delivery: ["poll", "push"])
    func buildFinished(project: String? = nil) -> String { "" }

    /// A deployment finished.
    @MCPEvent(delivery: ["webhook"])
    func deployed() -> String { "" }

    /// Echoes its input.
    /// - Parameter text: The text to echo.
    /// - Returns: The same text.
    @MCPTool(description: "Echoes its input")
    func echo(text: String) -> String { text }
}

/// Records what a stream sends; a send of one method can be held until released.
actor StreamSendRecorder {
    private(set) var messages: [JSONRPCMessage] = []
    private var holdMethod: String?
    private var held: CheckedContinuation<Void, Never>?
    private var heldWaiters: [CheckedContinuation<Void, Never>] = []
    private var countWaiters: [(Int, CheckedContinuation<Void, Never>)] = []

    /// Holds the next send of `method` until ``release()``.
    func holdNext(_ method: String) { holdMethod = method }

    func record(_ message: JSONRPCMessage) async {
        if let holdMethod, message.method == holdMethod {
            self.holdMethod = nil
            await withCheckedContinuation { continuation in
                held = continuation
                heldWaiters.forEach { $0.resume() }
                heldWaiters = []
            }
        }
        messages.append(message)
        let ready = countWaiters.filter { messages.count >= $0.0 }
        countWaiters.removeAll { messages.count >= $0.0 }
        ready.forEach { $0.1.resume() }
    }

    /// Waits until a held send is parked.
    func waitUntilHeld() async {
        if held != nil { return }
        await withCheckedContinuation { heldWaiters.append($0) }
    }

    func release() {
        held?.resume()
        held = nil
    }

    func waitForCount(_ count: Int) async {
        if messages.count >= count { return }
        await withCheckedContinuation { countWaiters.append((count, $0)) }
    }
}

/// Wire helpers shared by the `events/stream` suites.
enum EventStreamTestWire {
    static let meta: JSONValue = .object([
        MCPMetaKey.protocolVersion: .string("2026-07-28"),
        "accessToken": .string("alice")
    ])

    static func streamRequest(id: Int, _ params: EventsStreamParams) throws -> JSONRPCMessage {
        var dictionary = try JSONDictionary(encoding: params)
        dictionary["_meta"] = meta
        return .request(id: id, method: MCPEventsExtension.streamMethod, params: .object(dictionary))
    }

    static func subscriptionID(_ message: JSONRPCMessage) -> JSONValue? {
        switch message {
        case .notification(let data): return data.params?["_meta"]?[MCPMetaKey.subscriptionId]
        case .response(let data): return data.result?["_meta"]?[MCPMetaKey.subscriptionId]
        default: return nil
        }
    }

    /// Waits, yielding, until `condition` holds; no wall clock involved.
    static func eventually(_ condition: () async -> Bool) async -> Bool {
        for _ in 0..<100_000 {
            if await condition() { return true }
            await Task.yield()
        }
        return await condition()
    }
}
#endif
