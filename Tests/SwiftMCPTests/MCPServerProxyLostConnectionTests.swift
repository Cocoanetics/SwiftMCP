#if Client && Server && canImport(Darwin)
import Foundation
import Testing
@testable import SwiftMCP

/// A server may close a pooled connection at the very moment a POST goes out on
/// it. URLSession fails that POST with `networkConnectionLost` and leaves it to
/// the client to know whether the request can be sent again.
@Suite("MCPServerProxy lost connections", .loopbackShared, .timeLimit(.minutes(1)))
struct MCPServerProxyLostConnectionTests {
    /// Connects, and leaves two idle connections in the proxy's pool: a request
    /// that is repeated on the second one fails again.
    private func connect(
        to server: ConnectionClosingServer,
        era: MCPClientEraPreference = .legacy
    ) async throws -> MCPServerProxy {
        let proxy = MCPServerProxy(config: .sse(config: MCPServerSseConfig(url: server.url)))
        await proxy.setEraPreference(era)
        try await proxy.connect()
        server.gatherPings(2)
        async let first: Void = proxy.ping()
        async let second: Void = proxy.ping()
        _ = try await (first, second)
        return proxy
    }

    @Test("After a server restart, a ping reports the invalidated session and the proxy can reconnect",
          arguments: [MCPClientEraPreference.legacy, .auto])
    func pingAndReconnectAfterRestart(era: MCPClientEraPreference) async throws {
        let server = try ConnectionClosingServer()
        defer { server.stop() }
        let proxy = try await connect(to: server, era: era)
        defer { LoopbackTeardown.run { await proxy.disconnect() } }

        server.restart()
        await #expect {
            try await proxy.ping()
        } throws: { error in
            guard case MCPServerProxyError.sessionInvalidated = error else { return false }
            return true
        }
        #expect(server.closedUnderRequest == 1)

        // The handshake goes out on another connection the restart left behind.
        try await proxy.connect()
        try await proxy.ping()
        #expect(server.closedUnderRequest > 1)
    }

    @Test("A tool call that reached the server is never sent again")
    func deliveredToolCallIsNotRepeated() async throws {
        let server = try ConnectionClosingServer()
        defer { server.stop() }
        let proxy = try await connect(to: server)
        defer { LoopbackTeardown.run { await proxy.disconnect() } }

        server.closeConnections(after: .body)
        await #expect {
            _ = try await proxy.callTool("charge")
        } throws: { ($0 as? URLError)?.code == .networkConnectionLost }
        #expect(server.received("tools/call") == 1)
        #expect(server.closedUnderRequest == 1)
    }

    @Test("A tool call that never arrived in full is sent again and runs once")
    func undeliveredToolCallIsRepeated() async throws {
        let server = try ConnectionClosingServer()
        defer { server.stop() }
        let proxy = try await connect(to: server)
        defer { LoopbackTeardown.run { await proxy.disconnect() } }

        // More than both socket buffers hold, so the server's kernel cannot have
        // taken the whole request when the connection closes.
        let argument = String(repeating: "x", count: 16 << 20)
        server.closeConnections(after: .head)
        #expect(try await proxy.callTool("charge", arguments: ["data": .string(argument)]) == "done")
        #expect(server.received("tools/call") == 1)
        #expect(server.closedUnderRequest == 1)
    }

    @Test("A request is repeated once, not for as long as connections are lost")
    func repeatsOnlyOnce() async throws {
        let server = try ConnectionClosingServer()
        defer { server.stop() }
        let proxy = try await connect(to: server)
        defer { LoopbackTeardown.run { await proxy.disconnect() } }

        server.closeEveryConnection()
        await #expect {
            try await proxy.ping()
        } throws: { ($0 as? URLError)?.code == .networkConnectionLost }
        #expect(server.closedUnderRequest == 2)
    }

    @Test("Disconnecting ends a repeated request and closes its connection")
    func disconnectEndsRepeatedRequest() async throws {
        let server = try ConnectionClosingServer()
        defer { server.stop() }
        let proxy = try await connect(to: server)

        server.closeConnections(after: .body)
        server.stopAnswering()
        let ping = Task { try await proxy.ping() }
        #expect(await HTTPTransportTestHelpers.waitForCondition { server.unanswered == 1 })
        #expect(server.closedUnderRequest == 1)

        await proxy.disconnect()
        await #expect(throws: CancellationError.self) { try await ping.value }
        #expect(await HTTPTransportTestHelpers.waitForCondition { server.unanswered == 0 })
    }

    @Test("A request cancelled just as its connection is lost is not sent again")
    @available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, visionOS 2.0, *)
    func cancelledRequestIsNotRepeated() async throws {
        let server = try ConnectionClosingServer()
        defer { server.stop() }
        server.closeEveryConnection()
        let session = MCPProxyHTTPSession(configuration: .ephemeral)
        defer { session.retire() }
        let request = try server.request("ping")
        let caller = StepwiseExecutor()
        let ping = Task(executorPreference: caller) {
            _ = try await session.data(for: request, isRepeatable: true)
        }

        await caller.runUntilSuspended()
        #expect(await HTTPTransportTestHelpers.waitForCondition { caller.canContinue })
        // The connection is lost, and the caller is the next to learn of it.
        ping.cancel()
        await caller.runUntilSuspended()

        await #expect(throws: CancellationError.self) { try await ping.value }
        #expect(session.startedTasks == 1)
        #expect(server.closedUnderRequest == 1)
    }

    @Test("Disconnecting just as a repeated request is answered closes its connection")
    @available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, visionOS 2.0, *)
    func disconnectDropsRepeatedResponse() async throws {
        let server = try ConnectionClosingServer()
        defer { server.stop() }
        let session = MCPProxyHTTPSession(configuration: .ephemeral)
        _ = try await session.data(for: server.request("ping"))
        server.closeConnections(after: .body)
        let request = try server.request("subscriptions/listen")
        let caller = StepwiseExecutor()
        let listen = Task(executorPreference: caller) {
            _ = try await session.bytes(for: request, isRepeatable: true)
        }

        await caller.runUntilSuspended()
        #expect(await HTTPTransportTestHelpers.waitForCondition { caller.canContinue })
        #expect(server.closedUnderRequest == 1)
        await caller.runUntilSuspended()
        #expect(await HTTPTransportTestHelpers.waitForCondition { caller.canContinue })
        // The second request is answered with a stream, which the caller does not have yet.
        #expect(server.openConnections == 1)
        session.retire()
        await caller.runUntilSuspended()

        await #expect(throws: CancellationError.self) { try await listen.value }
        #expect(await HTTPTransportTestHelpers.waitForCondition { server.openConnections == 0 })
    }
}

/// Runs a task only when told to, so that a test can act while it waits to go on.
@available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, visionOS 2.0, *)
private final class StepwiseExecutor: TaskExecutor, @unchecked Sendable {
    private let lock = NSLock()
    private var jobs: [UnownedJob] = []

    /// Whether what the task waited for has happened.
    var canContinue: Bool { lock.withLock { !jobs.isEmpty } }

    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        lock.withLock { jobs.append(job) }
    }

    /// Runs the task until it waits for something outside, or ends.
    func runUntilSuspended() async {
        await withCheckedContinuation { finished in
            DispatchQueue.global().async { [self] in
                while let job = lock.withLock({ jobs.isEmpty ? nil : jobs.removeFirst() }) {
                    job.runSynchronously(on: asUnownedTaskExecutor())
                }
                finished.resume()
            }
        }
    }
}
#endif
