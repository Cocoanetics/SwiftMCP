#if Server
import Foundation
import HTTPTypes
import Logging
import NIOCore
import NIOPosix
import Testing
@testable import SwiftMCP

/// `terminate()` checks `channel.isActive` and then schedules on that channel's
/// loop. Stopping the adapter in between used to shut the loop down under the call.
@Suite("HTTP SSE shutdown race", .serialized, .loopbackShared, .timeLimit(.minutes(1)))
struct HTTPSSEShutdownRaceTests {
    @Test("stop() between terminate()'s liveness check and its event-loop schedule")
    func stopBetweenTerminateCheckAndSchedule() async throws {
        let engine = CapturingStreamEngine()
        let adapter = NIOHTTPServerAdapter(
            engine: engine, logger: Logger(label: "HTTPSSEShutdownRaceTests")
        )
        let port = try await adapter.start()
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let gate = BlockingGate()
        defer { gate.open() }
        var client: Channel?
        do {
            client = try await openStream(group: group, port: port)
            #expect(await HTTPTransportTestHelpers.waitForCondition { engine.connection.value != nil })
            let connection = try #require(engine.connection.value as? NIOSSEConnection)
            let armed = HTTPTransportBox(true)
            connection.beforeSchedulingOnEventLoop = {
                let shouldPause = armed.value
                armed.value = false
                guard shouldPause else { return }
                gate.enterAndWait()
            }

            Thread.detachNewThread { connection.terminate() }
            #expect(await HTTPTransportTestHelpers.waitForCondition { gate.hasEntered })

            let stopFinished = HTTPTransportBox(false)
            let stopTask = Task {
                try await adapter.shutdown()
                stopFinished.value = true
            }
            #expect(await HTTPTransportTestHelpers.waitForCondition {
                stopFinished.value || adapter.isWaitingForInFlightLoopCalls
            })
            #expect(
                !stopFinished.value,
                "shutdown() must wait until terminate() has scheduled onto the still-running event loop"
            )

            gate.open()
            try await stopTask.value
            connection.terminate()
            connection.endResponse()
            try? await client?.close().get()
            try await shutDown(group)
        } catch {
            gate.open()
            try? await adapter.shutdown()
            try? await client?.close().get()
            try? await shutDown(group)
            throw error
        }
    }
}

/// Answers GET with one SSE stream and keeps the bound connection for the test.
private final class CapturingStreamEngine: MCPHTTPEngine {
    let configuredHost = "127.0.0.1"
    let configuredPort = 0
    let events = AsyncStream<Data>.makeStream()
    let connection = HTTPTransportBox<(any SSEConnection)?>(nil)

    func maxBodySize(for head: HTTPRequest) -> Int { 0 }

    func handle(head: HTTPRequest, bodyStream: AsyncStream<Data>) async -> EngineResponse {
        for await _ in bodyStream {}
        events.continuation.yield(Data("data: open\n\n".utf8))
        let registration = SSERegistration(sessionID: UUID(), streamID: UUID())
        return EngineResponse(
            status: .ok, headerFields: [:], body: .sse(stream: events.stream, registration: registration)
        )
    }

    func registerConnection(
        _ connection: any SSEConnection, for registration: SSERegistration
    ) async -> SSEConnectionToken? {
        self.connection.value = connection
        return SSEConnectionToken(streamID: registration.streamID, connectionToken: UUID())
    }

    func connectionDisconnected(_ token: SSEConnectionToken) async {}
}

private func openStream(group: EventLoopGroup, port: Int) async throws -> Channel {
    let bytes = HTTPTransportBox(Data())
    let channel = try await ClientBootstrap(group: group)
        .channelInitializer { $0.pipeline.addHandler(HTTPResponseBytes(bytes: bytes)) }
        .connect(host: "127.0.0.1", port: port).get()
    let request = "GET /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\nAccept: text/event-stream\r\n\r\n"
    try await channel.writeAndFlush(channel.allocator.buffer(string: request)).get()
    let opened = await HTTPTransportTestHelpers.waitForCondition {
        (String(bytes: bytes.value, encoding: .utf8) ?? "").contains("data: open")
    }
    guard opened else { throw TestError("Expected the SSE stream to open") }
    return channel
}

private func shutDown(_ group: EventLoopGroup) async throws {
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
        group.shutdownGracefully { error in
            if let error { continuation.resume(throwing: error) } else { continuation.resume() }
        }
    }
}

/// Lets a synchronous NIO schedule pause until the test opens the gate.
private final class BlockingGate: @unchecked Sendable {
    private let condition = NSCondition()
    private var entered = false
    private var opened = false

    var hasEntered: Bool {
        condition.lock()
        defer { condition.unlock() }
        return entered
    }

    func enterAndWait() {
        condition.lock()
        entered = true
        condition.broadcast()
        while !opened { condition.wait() }
        condition.unlock()
    }

    func open() {
        condition.lock()
        opened = true
        condition.broadcast()
        condition.unlock()
    }
}
#endif
