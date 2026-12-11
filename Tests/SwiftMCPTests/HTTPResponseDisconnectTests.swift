#if Server
import Foundation
import NIOCore
import NIOPosix
import Testing
#if canImport(Network)
import Network
#endif
@testable import SwiftMCP

@Suite("HTTP response disconnect", .serialized)
struct HTTPResponseDisconnectTests {
    @Test("Quiet custom streams terminate on client close or server stop", .loopbackShared, arguments: [false, true])
    func quietStreamDisconnect(serverShutdown: Bool) async throws {
        let first = QuietProducer()
        let second = QuietProducer()
        let transport = HTTPSSETransport(server: Calculator(), host: "127.0.0.1", port: 0)
        transport.addRoute(.get, "/fixture-quiet", handler: { _ in .eventStream(first.makeStream()) })
        transport.addRoute(.get, "/fixture-bystander", handler: { _ in .eventStream(second.makeStream()) })
        try await transport.start()
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        var clients: [Channel] = []
        let firstBytes = HTTPTransportBox(Data())
        let secondBytes = HTTPTransportBox(Data())
        do {
            let client = try await connect(
                group: group, port: transport.port, path: "/fixture-quiet", bytes: firstBytes
            )
            clients.append(client)
            let bystander = try await connect(
                group: group, port: transport.port, path: "/fixture-bystander", bytes: secondBytes
            )
            clients.append(bystander)
            let opened = await HTTPTransportTestHelpers.waitForCondition {
                firstBytes.value.range(of: Data("data: quiet-stream-open\n\n".utf8)) != nil
                    && secondBytes.value.range(of: Data("data: quiet-stream-open\n\n".utf8)) != nil
            }
            #expect(opened)
            if serverShutdown {
                try await transport.stop()
            } else {
                try await client.close().get()
            }
            let ended = await HTTPTransportTestHelpers.waitForCondition(timeoutNanoseconds: 5_000_000_000) {
                first.terminated.value
            }
            #expect(ended, "The socket close must terminate a quiet producer without another chunk")
            if !serverShutdown {
                await expectBystanderUsable(second, bytes: secondBytes)
                try await transport.stop()
            }
            #expect(second.terminated.value, "Whole-server stop must cancel and join the remaining quiet consumer")
        } catch {
            for client in clients { try? await client.close().get() }
            try? await transport.stop()
            try? await shutDown(group)
            throw error
        }
        for client in clients { try? await client.close().get() }
        try await shutDown(group)
    }

    /// On Darwin NIO sees EOF or a reset only by reading, and the pipeline
    /// handler swallows reads while a response is pending (#339).
    @Test("Quiet custom streams terminate on client FIN or RST", .loopbackShared, arguments: ["fin", "reset"])
    func quietStreamPeerEnd(mode: String) async throws {
        let producer = QuietProducer()
        let transport = HTTPSSETransport(server: Calculator(), host: "127.0.0.1", port: 0)
        transport.addRoute(.get, "/fixture-quiet", handler: { _ in .eventStream(producer.makeStream()) })
        try await transport.start()
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let bytes = HTTPTransportBox(Data())
        var client: Channel?
        do {
            let channel = try await connect(group: group, port: transport.port, path: "/fixture-quiet", bytes: bytes)
            client = channel
            let opened = await HTTPTransportTestHelpers.waitForCondition {
                bytes.value.range(of: Data("data: quiet-stream-open\n\n".utf8)) != nil
            }
            #expect(opened)
            if mode == "fin" {
                try await channel.close(mode: .output).get()
            } else {
                // A zero linger timeout makes close() abort with RST.
                let provider = try #require(channel as? SocketOptionProvider)
                try await provider.setSoLinger(linger(l_onoff: 1, l_linger: 0)).get()
                try await channel.close().get()
            }
            let ended = await HTTPTransportTestHelpers.waitForCondition(timeoutNanoseconds: 5_000_000_000) {
                producer.terminated.value
            }
            #expect(ended, "A client \(mode) must terminate a quiet producer without another chunk")
        } catch {
            try? await client?.close().get()
            try? await transport.stop()
            try? await shutDown(group)
            throw error
        }
        try? await client?.close().get()
        try await transport.stop()
        try await shutDown(group)
    }

    /// A streaming-input route may answer before its body arrives. Its request
    /// end, not the stream start, must arm the closure detection then.
    @Test("Quiet streams that answer before the request body still end on FIN or RST", .loopbackShared,
          arguments: ["fin", "reset"])
    func earlyStreamPeerEnd(mode: String) async throws {
        let producer = QuietProducer()
        let transport = HTTPSSETransport(server: Calculator(), host: "127.0.0.1", port: 0)
        transport.addRoute(.post, "/fixture-early", streamingHandler: { _ in .eventStream(producer.makeStream()) })
        try await transport.start()
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let bytes = HTTPTransportBox(Data())
        var client: Channel?
        do {
            let head = "POST /fixture-early HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 1\r\n\r\n"
            let channel = try await connect(group: group, port: transport.port, request: head, bytes: bytes)
            client = channel
            let opened = await HTTPTransportTestHelpers.waitForCondition {
                bytes.value.range(of: Data("data: quiet-stream-open\n\n".utf8)) != nil
            }
            #expect(opened)
            try await channel.writeAndFlush(channel.allocator.buffer(string: "x")).get()
            // Let the server read the body's end before the client leaves.
            try await Task.sleep(nanoseconds: 200_000_000)
            #expect(!producer.terminated.value)
            if mode == "fin" {
                try await channel.close(mode: .output).get()
            } else {
                let provider = try #require(channel as? SocketOptionProvider)
                try await provider.setSoLinger(linger(l_onoff: 1, l_linger: 0)).get()
                try await channel.close().get()
            }
            let ended = await HTTPTransportTestHelpers.waitForCondition(timeoutNanoseconds: 5_000_000_000) {
                producer.terminated.value
            }
            #expect(ended, "A client \(mode) after the request body must terminate a quiet early stream")
        } catch {
            try? await client?.close().get()
            try? await transport.stop()
            try? await shutDown(group)
            throw error
        }
        try? await client?.close().get()
        try await transport.stop()
        try await shutDown(group)
    }

    #if canImport(Network)
    /// The same peer ends from a Network.framework client, as URLSession and
    /// relay agents use on Apple platforms.
    @Test("Quiet custom streams terminate when an NWConnection client leaves", .loopbackShared,
          arguments: ["fin", "reset"])
    func quietStreamNetworkClientEnd(mode: String) async throws {
        let producer = QuietProducer()
        let transport = HTTPSSETransport(server: Calculator(), host: "127.0.0.1", port: 0)
        transport.addRoute(.get, "/fixture-quiet", handler: { _ in .eventStream(producer.makeStream()) })
        try await transport.start()
        let connection = NWConnection(
            host: "127.0.0.1", port: NWEndpoint.Port(integerLiteral: UInt16(transport.port)), using: .tcp
        )
        let received = HTTPTransportBox(false)
        connection.start(queue: .global())
        connection.send(
            content: Data("GET /fixture-quiet HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n".utf8), completion: .idempotent
        )
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, _ in
            if data?.isEmpty == false { received.value = true }
        }
        let opened = await HTTPTransportTestHelpers.waitForCondition { received.value }
        #expect(opened)
        if mode == "fin" {
            connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .idempotent)
        } else {
            connection.forceCancel()
        }
        let ended = await HTTPTransportTestHelpers.waitForCondition(timeoutNanoseconds: 5_000_000_000) {
            producer.terminated.value
        }
        #expect(ended, "A Network.framework client \(mode) must terminate a quiet producer")
        connection.forceCancel()
        try await transport.stop()
    }
    #endif

    /// The read that watches for peer closure must not let a pipelined request
    /// overtake the streaming response it arrived behind.
    @Test("A pipelined request waits for the streaming response before it", .loopbackShared)
    func pipelinedRequestWaitsForStream() async throws {
        let producer = QuietProducer()
        let transport = HTTPSSETransport(server: Calculator(), host: "127.0.0.1", port: 0)
        transport.addRoute(.get, "/fixture-quiet", handler: { _ in .eventStream(producer.makeStream()) })
        transport.addRoute(.get, "/fixture-plain", handler: { _ in
            .eventStream(AsyncStream { continuation in
                continuation.yield(Data("data: plain\n\n".utf8))
                continuation.finish()
            })
        })
        try await transport.start()
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let bytes = HTTPTransportBox(Data())
        var client: Channel?
        do {
            let channel = try await connect(group: group, port: transport.port, path: "/fixture-quiet", bytes: bytes)
            client = channel
            let opened = await HTTPTransportTestHelpers.waitForCondition {
                bytes.value.range(of: Data("data: quiet-stream-open\n\n".utf8)) != nil
            }
            #expect(opened)
            let pipelined = "GET /fixture-plain HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"
            try await channel.writeAndFlush(channel.allocator.buffer(string: pipelined)).get()
            let overtaken = await HTTPTransportTestHelpers.waitForCondition(timeoutNanoseconds: 500_000_000) {
                bytes.value.range(of: Data("data: plain\n\n".utf8)) != nil
            }
            #expect(!overtaken, "The pipelined response must wait for the open stream")
            #expect(!producer.terminated.value)
            producer.continuation.value?.finish()
            let served = await HTTPTransportTestHelpers.waitForCondition(timeoutNanoseconds: 5_000_000_000) {
                bytes.value.range(of: Data("data: plain\n\n".utf8)) != nil
            }
            #expect(served, "The pipelined request is served once the stream ends")
        } catch {
            try? await client?.close().get()
            try? await transport.stop()
            try? await shutDown(group)
            throw error
        }
        try? await client?.close().get()
        try await transport.stop()
        try await shutDown(group)
    }

    private func expectBystanderUsable(_ producer: QuietProducer, bytes: HTTPTransportBox<Data>) async {
        #expect(!producer.terminated.value)
        producer.continuation.value?.yield(Data("data: still-open\n\n".utf8))
        let delivered = await HTTPTransportTestHelpers.waitForCondition {
            bytes.value.range(of: Data("data: still-open\n\n".utf8)) != nil
        }
        #expect(delivered, "Closing one response must leave the other connection usable")
    }

    private func connect(
        group: EventLoopGroup, port: Int, path: String, bytes: HTTPTransportBox<Data>
    ) async throws -> Channel {
        try await connect(
            group: group, port: port, request: "GET \(path) HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", bytes: bytes
        )
    }

    private func connect(
        group: EventLoopGroup, port: Int, request: String, bytes: HTTPTransportBox<Data>
    ) async throws -> Channel {
        let reader = HTTPResponseBytes(bytes: bytes)
        let channel = try await ClientBootstrap(group: group)
            .channelInitializer { $0.pipeline.addHandler(reader) }
            .connect(host: "127.0.0.1", port: port).get()
        do {
            try await channel.writeAndFlush(channel.allocator.buffer(string: request)).get()
            return channel
        } catch {
            try? await channel.close().get()
            throw error
        }
    }

    private func shutDown(_ group: EventLoopGroup) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            group.shutdownGracefully { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            }
        }
    }
}

private final class QuietProducer: Sendable {
    let terminated = HTTPTransportBox(false)
    // Keep the continuation alive: the producer ends only when its consumer
    // cancels, rather than because the test releases its last reference.
    let continuation = HTTPTransportBox<AsyncStream<Data>.Continuation?>(nil)

    func makeStream() -> AsyncStream<Data> {
        AsyncStream { continuation in
            continuation.onTermination = { [terminated] _ in terminated.value = true }
            self.continuation.value = continuation
            continuation.yield(Data("data: quiet-stream-open\n\n".utf8))
        }
    }
}

/// A real TCP HTTP reader used on every server platform, including those
/// where FoundationNetworking does not provide URLSession.AsyncBytes.
private final class HTTPResponseBytes: ChannelInboundHandler, Sendable {
    typealias InboundIn = ByteBuffer
    let bytes: HTTPTransportBox<Data>

    init(bytes: HTTPTransportBox<Data>) { self.bytes = bytes }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let buffer = unwrapInboundIn(data)
        bytes.modify { $0.append(contentsOf: buffer.readableBytesView) }
    }
}
#endif
