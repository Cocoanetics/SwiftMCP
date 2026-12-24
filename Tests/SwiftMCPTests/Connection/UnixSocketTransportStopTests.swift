#if Server && Client && !os(Windows)
import Foundation
import NIOEmbedded
import NIOPosix
import Testing
@testable import SwiftMCP

/// What stops a `UnixSocketTransport` from inside must do so at once: the owner may start the
/// transport again as soon as it has stopped, and a stop that comes later would end that start.
@Suite("Unix socket transport stops from inside", .timeLimit(.minutes(1)))
struct UnixSocketTransportStopTests {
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

    @Test("A stop that is requested while starting ends that start, and no later one")
    func stopWhileStarting() async throws {
        let lifecycle = UnixSocketLifecycle()
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let listening = UnixSocketLifecycle.Listening(
            group: group, listener: EmbeddedChannel(), file: try #require(.init(path: "/"))
        )

        #expect(lifecycle.beginStarting())
        #expect(lifecycle.stop { _ in Task {} } == nil)
        let teardown = lifecycle.finishStarting(listening) { _ in Task { lifecycle.finishStopping() } }
        #expect(lifecycle.listening == nil)
        await teardown?.value

        #expect(lifecycle.beginStarting())
        #expect(lifecycle.finishStarting(listening) { _ in Task {} } == nil)
        #expect(lifecycle.listening != nil)
        try await group.shutdownGracefully()
    }
}
#endif
