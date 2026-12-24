#if Server
import Foundation
import HTTPTypes
import Logging
import NIOCore
import NIOEmbedded
import NIOHTTPTypes
import Testing
@testable import SwiftMCP

/// Dropping a stream, for example with its session, both ends its response and
/// terminates its connection. Whichever reaches the channel first decides what
/// becomes of the socket.
@Suite("NIO SSE connection termination", .timeLimit(.minutes(1)))
struct NIOSSEConnectionTests {
    /// A channel whose client has a stream open, with its first event written.
    private func openStream(on engine: SingleStreamEngine) async throws -> (NIOAsyncTestingChannel, any SSEConnection) {
        let logger = Logger(label: "NIOSSEConnectionTests")
        let registry = NIOConnectionRegistry(logger: logger)
        let handler = NIOHTTPChannelHandler(engine: engine, logger: logger, connections: registry)
        let channel = await NIOAsyncTestingChannel(handler: handler)
        try await channel.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 80)).get()
        #expect(registry.register(channel))

        engine.events.continuation.yield(Data("data: open\n\n".utf8))
        try await send(.get, on: channel)
        guard case .head = try await channel.waitForOutboundWrite(as: HTTPResponsePart.self),
              case .body = try await channel.waitForOutboundWrite(as: HTTPResponsePart.self) else {
            throw TestError("Expected the stream's head and its first event")
        }
        // The adapter binds the connection before it drains the stream.
        return (channel, try #require(engine.connection.value))
    }

    private func send(_ method: HTTPRequest.Method, on channel: NIOAsyncTestingChannel) async throws {
        let head = HTTPRequest(method: method, scheme: "http", authority: "localhost", path: "/mcp")
        try await channel.writeInbound(HTTPRequestPart.head(head))
        try await channel.writeInbound(HTTPRequestPart.end(nil))
    }

    @Test("Once a stream's response is complete, terminating it spares the client's next request")
    func terminateAfterResponseEnd() async throws {
        let engine = SingleStreamEngine()
        let (channel, connection) = try await openStream(on: engine)

        engine.events.continuation.finish()
        guard case .end = try await channel.waitForOutboundWrite(as: HTTPResponsePart.self) else {
            throw TestError("Expected the end of the stream's response")
        }
        connection.terminate()

        try await send(.post, on: channel)
        guard case .head(let answer) = try await channel.waitForOutboundWrite(as: HTTPResponsePart.self) else {
            throw TestError("Expected an answer to the next request")
        }
        #expect(answer.status == .accepted)
        #expect(channel.isActive)
        _ = try await channel.finish(acceptAlreadyClosed: true)
    }

    @Test("Terminating a stream that is still open cuts its response off")
    func terminateBeforeResponseEnd() async throws {
        let engine = SingleStreamEngine()
        let (channel, connection) = try await openStream(on: engine)

        connection.terminate()
        try await channel.closeFuture.get()
        engine.events.continuation.finish()
        // A complete response would tell the client to keep using the socket.
        #expect(try await channel.finish(acceptAlreadyClosed: true).isClean)
    }
}

/// Answers a GET with one registered stream, and anything else with 202.
private final class SingleStreamEngine: MCPHTTPEngine {
    let configuredHost = "127.0.0.1"
    let configuredPort = 0
    let events = AsyncStream<Data>.makeStream()
    let connection = HTTPTransportBox<(any SSEConnection)?>(nil)

    func maxBodySize(for head: HTTPRequest) -> Int { 0 }

    func handle(head: HTTPRequest, bodyStream: AsyncStream<Data>) async -> EngineResponse {
        // The handler closes a connection whose request was answered before its end.
        for await _ in bodyStream {}
        guard head.method == .get else {
            return EngineResponse(status: .accepted, headerFields: [:], body: .buffered(nil))
        }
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
#endif
