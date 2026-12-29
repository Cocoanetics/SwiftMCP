#if Server
import Foundation
@testable import SwiftMCP

/// Gives other tasks the time to do what a test expects them not to do: 1,000 turns, but at most a
/// second. On a busy machine with four cores one turn can take 60 ms (#457).
func letOtherTasksRun() async {
    let start = ContinuousClock.now
    for _ in 0..<1_000 where ContinuousClock.now - start < .seconds(1) {
        await Task.yield()
    }
}

/// An actor whose test waits suspend until its state changes.
///
/// Cancelling a waiting task resumes it at once. A test's time limit cancels the
/// test, so a message that never comes fails that test by name instead of
/// leaving it, and the whole run, waiting forever.
protocol CancellableWaiting: Actor {
    /// The suspended waits, by the id their cancellation handler resumes them with.
    var waiters: [UUID: CheckedContinuation<Void, Never>] { get set }
}

extension CancellableWaiting {
    /// Suspends until the next ``notifyWaiters()``, or until the task is cancelled.
    func waitForChange() async {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume()
                    return
                }
                waiters[id] = continuation
            }
        } onCancel: {
            Task { await self.stopWaiting(id) }
        }
    }

    /// Resumes every waiting task, so each checks again what it waits for.
    func notifyWaiters() {
        let waiting = waiters
        waiters = [:]
        waiting.values.forEach { $0.resume() }
    }

    private func stopWaiting(_ id: UUID) {
        waiters.removeValue(forKey: id)?.resume()
    }
}

/// A heartbeat clock the test advances by hand: each `sleep` parks until `fire()`.
actor ManualHeartbeatClock: CancellableWaiting {
    private var sleepers: [UUID: CheckedContinuation<Void, Error>] = [:]
    var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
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
                notifyWaiters()
            }
        } onCancel: {
            Task { await self.cancel(id) }
        }
    }

    private func cancel(_ id: UUID) {
        sleepers.removeValue(forKey: id)?.resume(throwing: CancellationError())
    }

    /// Waits until at least `count` sleepers are parked, or until the task is cancelled.
    func waitForSleepers(_ count: Int) async {
        while sleepers.count < count, !Task.isCancelled {
            await waitForChange()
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
actor StreamSendRecorder: CancellableWaiting {
    private(set) var messages: [JSONRPCMessage] = []
    private var holdMethod: String?
    private var held: CheckedContinuation<Void, Never>?
    var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]

    /// Holds the next send of `method` until ``release()``.
    func holdNext(_ method: String) { holdMethod = method }

    func record(_ message: JSONRPCMessage) async {
        if let holdMethod, message.method == holdMethod {
            self.holdMethod = nil
            await withCheckedContinuation { continuation in
                held = continuation
                notifyWaiters()
            }
        }
        messages.append(message)
        notifyWaiters()
    }

    /// Waits until a held send is parked, or until the task is cancelled.
    func waitUntilHeld() async {
        while held == nil, !Task.isCancelled {
            await waitForChange()
        }
    }

    /// Lets the held send go. If none is held yet, it passes when it comes: a
    /// cancelled ``waitUntilHeld()`` returns before there is one.
    func release() {
        holdMethod = nil
        held?.resume()
        held = nil
    }

    /// Waits until `count` messages were sent, or until the task is cancelled:
    /// then fewer may have been.
    func waitForCount(_ count: Int) async {
        while messages.count < count, !Task.isCancelled {
            await waitForChange()
        }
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

    /// Waits until `condition` holds, for at most `timeout`; a cancelled wait ends at once.
    ///
    /// A bound in time, not in turns: 100,000 turns can be over in 30 ms, before a client's
    /// disconnect has crossed the socket to a busy server (#486).
    static func eventually(
        within timeout: Duration = .seconds(20),
        _ condition: () async -> Bool
    ) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            do {
                try await Task.sleep(for: .milliseconds(2))
            } catch {
                break
            }
        }
        return await condition()
    }
}
#endif
