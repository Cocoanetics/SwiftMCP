#if Server && Client && !os(Windows)
import Foundation
import NIOEmbedded
import NIOPosix
// The SPI behind ServiceLifecycleTestKit: it shuts a task down gracefully without a `ServiceGroup`.
@_spi(TestKit) import ServiceLifecycle
import Testing
@testable import SwiftMCP

/// The owner of a `UnixSocketTransport` may start it again as soon as it has stopped. What stops it
/// from inside belongs to one start, and must leave a later one alone.
@Suite("Unix socket transport stops from inside", .timeLimit(.minutes(1)))
struct UnixSocketTransportStopTests {
    /// What ends a `run()` besides `stop()`.
    enum Ending: CaseIterable {
        case cancellation, gracefulShutdown
    }

    /// A client can connect and call a tool.
    private func expectService(from transport: UnixSocketTransport) async throws {
        let proxy = MCPServerProxy(config: .unix(config: MCPServerUnixConfig(path: transport.path)))
        try await proxy.connect()
        #expect(try await proxy.callTool("whoAmI") == expectedPeer())
        await proxy.disconnect()
    }

    /// What a transport holds while it listens, for the tests of its state alone.
    private func makeListening() throws -> UnixSocketLifecycle.Listening {
        UnixSocketLifecycle.Listening(
            group: MultiThreadedEventLoopGroup(numberOfThreads: 1), listener: EmbeddedChannel(),
            file: try #require(.init(path: "/"))
        )
    }

    @Test("As soon as its listener has closed, a transport is stopping", needsSocketFiles)
    func stopsWithItsListener() async throws {
        let directory = try SocketDirectory()
        defer { directory.remove() }
        let transport = UnixSocketTransport(path: directory.socket)
        try await transport.start()
        let listener = try #require(transport.lifecycle.listening?.listener)

        // The answer comes from the event loop, right behind the transport's own callback. Asking
        // the future for it later would be too late: the stop takes the event loop away.
        let isStillListening = await withCheckedContinuation { answer in
            listener.closeFuture.whenComplete { _ in
                answer.resume(returning: transport.lifecycle.listening != nil)
            }
            listener.close(promise: nil)
        }
        #expect(!isStillListening)

        try await transport.stop()  // waits for the stop under way
        #expect(fileInfo(directory.socket) == nil)
    }

    @Test("A run() that finds the transport running waits for it, and still stops it", needsSocketFiles,
          arguments: Ending.allCases)
    func endsRun(by ending: Ending) async throws {
        let directory = try SocketDirectory()
        defer { directory.remove() }
        let transport = UnixSocketTransport(path: directory.socket)
        try await transport.start()
        let shutdown = GracefulShutdownManager()
        let run = TaskLocals.$gracefulShutdownManager.withValue(shutdown) {
            Task { try await transport.run() }
        }

        switch ending {
        case .cancellation: run.cancel()
        case .gracefulShutdown: shutdown.shutdownGracefully()
        }
        try await run.value
        #expect(fileInfo(directory.socket) == nil)
    }

    @Test("Ending an old run() leaves the next start alone, while it starts and when it listens",
          needsSocketFiles, arguments: Ending.allCases, [true, false])
    @available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, visionOS 2.0, *)
    func endsOldRunAfterRestart(by ending: Ending, whileStarting: Bool) async throws {
        let directory = try SocketDirectory()
        defer { directory.remove() }
        let transport = UnixSocketTransport(server: UnixSocketTestServer(), path: directory.socket)
        try await transport.start()
        let shutdown = GracefulShutdownManager()
        let caller = StepwiseExecutor()
        let oldRun = TaskLocals.$gracefulShutdownManager.withValue(shutdown) {
            Task(executorPreference: caller) { try await transport.run() }
        }
        await caller.runUntilSuspended()

        // The stop tells `run()` to return, but the transport starts again before it gets to that.
        try await transport.stop()
        let owner = StepwiseExecutor()
        let restart = Task(executorPreference: owner) { try await transport.start() }
        await owner.runUntilSuspended()
        if !whileStarting {
            owner.release()
            try await restart.value
        }
        switch ending {
        case .cancellation: oldRun.cancel()
        case .gracefulShutdown: shutdown.shutdownGracefully()
        }
        owner.release()
        try await restart.value
        #expect(transport.lifecycle.listening != nil)

        caller.release()
        try await oldRun.value
        try await expectService(from: transport)
        try await transport.stop()
    }

    @Test("A run() that goes on only after a restart returns, and leaves the new start alone",
          needsSocketFiles, arguments: [true, false])
    @available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, visionOS 2.0, *)
    func restartsBeforeRunWaits(isCancelled: Bool) async throws {
        let directory = try SocketDirectory()
        defer { directory.remove() }
        let transport = UnixSocketTransport(server: UnixSocketTestServer(), path: directory.socket)
        let caller = StepwiseExecutor()
        let hasReturned = HTTPTransportBox(false)
        let oldRun = Task(executorPreference: caller) {
            try await transport.run()
            hasReturned.value = true
        }
        await caller.runUntilSuspended()

        // Requested before the socket listens, a stop has `run()` itself wait for its start to end.
        try await transport.stop()
        #expect(await HTTPTransportTestHelpers.waitForCondition { caller.canContinue })
        await caller.runUntilSuspended()
        try await transport.stop()  // waits for the stop under way

        // That start has ended, but the next one is there before `run()` goes on.
        try await transport.start()
        if isCancelled { oldRun.cancel() }
        caller.release()
        #expect(await HTTPTransportTestHelpers.waitForCondition { hasReturned.value })
        #expect(transport.lifecycle.listening != nil)

        try await expectService(from: transport)
        try await transport.stop()
    }

    @Test("A late stop of one start leaves the next one alone, while it starts and when it listens")
    func lateStop() async throws {
        let lifecycle = UnixSocketLifecycle()
        let listening = try makeListening()
        let teardown = { (_: UnixSocketLifecycle.Listening) in Task { lifecycle.finishStopping() } }

        let first = lifecycle.beginStarting().generation
        #expect(lifecycle.finishStarting(listening, teardown) == nil)
        await lifecycle.stop(generation: first, teardown)?.value

        let second = lifecycle.beginStarting().generation
        #expect(lifecycle.stop(generation: first, teardown) == nil)
        #expect(lifecycle.finishStarting(listening, teardown) == nil)
        #expect(lifecycle.stop(generation: first, teardown) == nil)
        #expect(lifecycle.listening != nil)

        await lifecycle.stop(generation: second, teardown)?.value
        #expect(lifecycle.listening == nil)
        try await listening.group.shutdownGracefully()
    }

    @Test("A stop that is requested while starting ends that start, and no later one")
    func stopWhileStarting() async throws {
        let lifecycle = UnixSocketLifecycle()
        let listening = try makeListening()

        #expect(lifecycle.beginStarting().isNew)
        #expect(lifecycle.stop { _ in Task {} } == nil)
        let teardown = lifecycle.finishStarting(listening) { _ in Task { lifecycle.finishStopping() } }
        #expect(lifecycle.listening == nil)
        await teardown?.value

        #expect(lifecycle.beginStarting().isNew)
        #expect(lifecycle.finishStarting(listening) { _ in Task {} } == nil)
        #expect(lifecycle.listening != nil)
        try await listening.group.shutdownGracefully()
    }
}
#endif
