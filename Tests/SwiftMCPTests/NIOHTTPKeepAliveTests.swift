//
//  NIOHTTPKeepAliveTests.swift
//  SwiftMCP
//
//  Regression test for #359: the TCP keepalive and user-timeout options were
//  only applied under `canImport(Glibc)`, so a Static Linux SDK (musl) build
//  served HTTP/SSE without them and half-open clients stayed connected.
//

#if Server && (canImport(Darwin) || canImport(Glibc) || canImport(Musl))
import NIOCore
import NIOPosix
import Testing
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
@testable import SwiftMCP

@Suite("NIO HTTP keepalive")
struct NIOHTTPKeepAliveTests {
    @Test("Accepted connections carry the TCP keepalive options", .loopbackShared, .timeLimit(.minutes(1)))
    func acceptedConnectionsCarryKeepAlive() async throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let loop = group.next()
        let accepted = loop.makePromise(of: Channel.self)
        // Bounds the wait for the accept: a child channel whose options fail
        // to apply is closed before the initializer runs, so nothing else
        // would ever complete the promise.
        let acceptTimeout = loop.scheduleTask(in: .seconds(10)) {
            accepted.fail(ChannelError.connectTimeout(.seconds(10)))
        }
        let bootstrap = NIOHTTPServerAdapter.withKeepAlive(
            ServerBootstrap(group: group)
                .childChannelInitializer { channel in
                    accepted.succeed(channel)
                    return channel.eventLoop.makeSucceededFuture(())
                }
        )
        var server: Channel?
        var client: Channel?
        var child: Channel?
        do {
            let listener = try await bootstrap.bind(host: "127.0.0.1", port: 0).get()
            server = listener
            let port = try #require(listener.localAddress?.port)
            client = try await ClientBootstrap(group: group)
                .connectTimeout(.seconds(10))
                .connect(host: "127.0.0.1", port: port).get()
            let channel = try await accepted.futureResult.get()
            child = channel

            for (name, expected) in Self.expectedOptions {
                let value = try await channel.getOption(
                    ChannelOptions.tcpOption(NIOBSDSocket.Option(rawValue: name))
                ).get()
                #expect(value == expected, "TCP option \(name) should be \(expected), was \(value)")
            }
        } catch {
            await Self.tearDown(group, acceptTimeout, accepted, [child, client, server])
            throw error
        }
        await Self.tearDown(group, acceptTimeout, accepted, [child, client, server])
    }

    /// Completes the accept promise and closes every channel before the loop
    /// goes away, so neither a pending future nor an open socket outlives it.
    private static func tearDown(_ group: MultiThreadedEventLoopGroup, _ acceptTimeout: Scheduled<Void>,
                                 _ accepted: EventLoopPromise<Channel>, _ channels: [Channel?]) async {
        acceptTimeout.cancel()
        accepted.fail(ChannelError.ioOnClosedChannel)
        for channel in channels.compactMap({ $0 }) {
            try? await channel.close().get()
        }
        try? await group.shutdownGracefully()
    }

    private static var expectedOptions: [(CInt, CInt)] {
        #if canImport(Darwin)
        [(TCP_KEEPALIVE, 60), (TCP_KEEPINTVL, 15), (TCP_KEEPCNT, 4), (TCP_RXT_CONNDROPTIME, 120)]
        #else
        [(TCP_KEEPIDLE, 60), (TCP_KEEPINTVL, 15), (TCP_KEEPCNT, 4), (TCP_USER_TIMEOUT, 120_000)]
        #endif
    }
}
#endif
