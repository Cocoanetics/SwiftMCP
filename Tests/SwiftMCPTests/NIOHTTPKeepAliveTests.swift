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
    @Test("Accepted connections carry the TCP keepalive options", .loopbackShared)
    func acceptedConnectionsCarryKeepAlive() async throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let accepted = group.next().makePromise(of: Channel.self)
        let bootstrap = NIOHTTPServerAdapter.withKeepAlive(
            ServerBootstrap(group: group)
                .childChannelInitializer { channel in
                    accepted.succeed(channel)
                    return channel.eventLoop.makeSucceededFuture(())
                }
        )
        var server: Channel?
        var client: Channel?
        do {
            let listener = try await bootstrap.bind(host: "127.0.0.1", port: 0).get()
            server = listener
            let port = try #require(listener.localAddress?.port)
            client = try await ClientBootstrap(group: group).connect(host: "127.0.0.1", port: port).get()
            let channel = try await accepted.futureResult.get()

            for (name, expected) in Self.expectedOptions {
                let value = try await channel.getOption(
                    ChannelOptions.tcpOption(NIOBSDSocket.Option(rawValue: name))
                ).get()
                #expect(value == expected, "TCP option \(name) should be \(expected), was \(value)")
            }
        } catch {
            accepted.fail(error)
            try? await client?.close().get()
            try? await server?.close().get()
            try? await group.shutdownGracefully()
            throw error
        }
        try? await client?.close().get()
        try? await server?.close().get()
        try await group.shutdownGracefully()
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
