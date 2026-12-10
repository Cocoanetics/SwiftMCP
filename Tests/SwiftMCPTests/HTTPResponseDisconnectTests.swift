#if Server
import Foundation
import NIOCore
import NIOPosix
import Testing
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
        let reader = HTTPResponseBytes(bytes: bytes)
        let channel = try await ClientBootstrap(group: group)
            .channelInitializer { $0.pipeline.addHandler(reader) }
            .connect(host: "127.0.0.1", port: port).get()
        do {
            let request = "GET \(path) HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"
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
