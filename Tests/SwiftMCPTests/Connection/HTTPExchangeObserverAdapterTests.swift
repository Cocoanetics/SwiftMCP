#if Server
import Testing
import Foundation
import HTTPTypes
import NIOCore
import NIOPosix
@testable import SwiftMCP

/// What the NIO adapter reports for the buffered replies it writes, and for the
/// ones it drops, over a real socket.
@Suite("HTTP exchange observer over the NIO adapter", .serialized, .loopbackShared, .timeLimit(.minutes(1)))
struct HTTPExchangeObserverAdapterTests {
    private typealias Observer = HTTPExchangeObserverTests.Observer

    @Test("A written buffered reply is reported after its write, with the fields that went out")
    func writtenReply() async throws {
        let observer = Observer(limit: 0)
        try await withServer(observer) { transport, client in
            try await client.send("GET /nowhere HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", port: transport.port)
            let exchange = try #require(try await observer.wait(for: 1).first)
            #expect(exchange.status == .notFound)
            #expect(exchange.outcome == .completed)

            #expect(await HTTPTransportTestHelpers.waitForCondition { client.text.hasSuffix("\r\n\r\n") })
            let head = client.text.lowercased()
            #expect(!exchange.responseHeaderFields.isEmpty)
            for field in exchange.responseHeaderFields {
                #expect(head.contains("\(field.name.canonicalName): \(field.value.lowercased())\r\n"))
            }
        }
    }

    @Test("A body that outgrows its limit is answered 413 by the adapter, which interrupts the route's reply")
    func oversizedChunkedBody() async throws {
        let observer = Observer(limit: 0)
        let routes: (HTTPSSETransport) -> Void = { transport in
            transport.addRoute(.post, "/fixture-upload", maxBodySize: 1024, streamingHandler: { request in
                for await _ in request.body {}
                return .text("read")
            })
        }
        try await withServer(observer, routes: routes) { transport, client in
            // Chunked, with no Content-Length: the adapter finds the body too
            // large only while the route reads it.
            let body = String(repeating: "x", count: 4096)
            try await client.send(
                "POST /fixture-upload HTTP/1.1\r\nHost: 127.0.0.1\r\nTransfer-Encoding: chunked\r\n\r\n"
                    + "1000\r\n\(body)\r\n0\r\n\r\n",
                port: transport.port
            )
            let exchange = try #require(try await observer.wait(for: 1).first)
            #expect(exchange.status == .ok)
            #expect(exchange.outcome == .interrupted)

            // The adapter closes the connection after its 413; the route's
            // reply never goes out.
            #expect(await HTTPTransportTestHelpers.waitForCondition { client.isClosed })
            #expect(!client.text.contains("HTTP/1.1 200"))
        }
    }

    @Test("A client that resets before its buffered reply is written leaves the reply interrupted")
    func clientResetsFirst() async throws {
        let observer = Observer(limit: 0)
        let started = HTTPTransportBox(false)
        let (held, release) = AsyncStream<Void>.makeStream()
        // Closing the socket cancels the handler. Keep that cancellation from
        // ending the stream wait and releasing the reply before the test does.
        let replyReady = Task { for await _ in held {} }
        defer { release.finish() }
        let routes: (HTTPSSETransport) -> Void = { transport in
            transport.addRoute(.get, "/fixture-slow", streamingHandler: { [weak transport] _ in
                started.value = true
                await replyReady.value
                #expect(transport?.adapterConnectionCount == 0)
                return .text("late")
            })
        }
        try await withServer(observer, routes: routes) { transport, client in
            // Unblock the handler before withServer tries to join it on error.
            defer { release.finish() }
            // Leave the request body unfinished so NIO keeps reading while
            // the route holds its buffered reply. After a complete request,
            // its pipelining handler suppresses reads until a reply starts,
            // which can hide the reset on Darwin.
            try await client.send(
                "GET /fixture-slow HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 1\r\n\r\n",
                port: transport.port
            )
            try #require(await HTTPTransportTestHelpers.waitForCondition {
                transport.adapterConnectionCount == 1 && started.value
            })
            try await client.reset()
            // reset() only waits for the client socket. The server must see
            // closure before it is allowed to produce the buffered reply.
            try #require(await HTTPTransportTestHelpers.waitForCondition {
                transport.adapterConnectionCount == 0
            })
            #expect(observer.exchanges.isEmpty)
            release.finish()

            let exchange = try #require(try await observer.wait(for: 1).first)
            #expect(exchange.outcome == .interrupted)
        }
    }

    /// Runs `body` against a started transport and a raw client, then stops both.
    private func withServer(
        _ observer: Observer,
        routes: (HTTPSSETransport) -> Void = { _ in },
        _ body: (HTTPSSETransport, RawHTTPClient) async throws -> Void
    ) async throws {
        let transport = HTTPSSETransport(server: Calculator(), host: "127.0.0.1", port: 0)
        transport.exchangeObserver = observer
        routes(transport)
        try await transport.start()
        let client = RawHTTPClient()
        do {
            try await body(transport, client)
        } catch {
            await client.shutDown()
            try? await transport.stop()
            throw error
        }
        await client.shutDown()
        try await transport.stop()
    }
}

/// One raw HTTP/1.1 connection, keeping whatever the server sends back.
private final class RawHTTPClient: Sendable {
    private let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    private let received = HTTPTransportBox(Data())
    private let channel = HTTPTransportBox<Channel?>(nil)

    /// What the server has sent so far.
    var text: String { String(bytes: received.value, encoding: .utf8) ?? "" }

    /// Whether the connection was opened and has closed since.
    var isClosed: Bool { channel.value.map { !$0.isActive } ?? false }

    func send(_ request: String, port: Int) async throws {
        let reader = HTTPResponseBytes(bytes: received)
        let channel = try await ClientBootstrap(group: group)
            .channelInitializer { $0.pipeline.addHandler(reader) }
            .connect(host: "127.0.0.1", port: port).get()
        self.channel.value = channel
        try await channel.writeAndFlush(channel.allocator.buffer(string: request)).get()
    }

    /// Closes the connection with a reset rather than a FIN.
    func reset() async throws {
        let channel = try #require(self.channel.value)
        let provider = try #require(channel as? SocketOptionProvider)
        try await provider.setSoLinger(NIOLinger(l_onoff: 1, l_linger: 0)).get()
        try await channel.close().get()
    }

    func shutDown() async {
        try? await channel.value?.close().get()
        try? await group.shutdownGracefully()
    }
}
#endif
