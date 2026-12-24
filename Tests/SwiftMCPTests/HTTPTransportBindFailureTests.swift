//
//  HTTPTransportBindFailureTests.swift
//  SwiftMCP
//
//  A failed bind ends `start()` with a `TransportError` on every platform. On
//  Windows NIO reports it in the Winsock domain, where `IOError.errnoCode`
//  traps (#410). These tests open their sockets through NIO alone, so they
//  build wherever swift-nio does, Windows included.
//

#if Server
import Foundation
import NIOCore
import NIOPosix
import Testing
@testable import SwiftMCP

@Suite("HTTP transport bind failures", .serialized)
struct HTTPTransportBindFailureTests {

    @Test("A bind error is recognised in the domain NIO reports it in")
    func bindFailureIsRecognised() {
        #if os(Windows)
        // WSAEADDRINUSE, WSAEACCES, WSAEADDRNOTAVAIL and WSAECONNREFUSED:
        // reading `errnoCode` of any of them ends the process.
        let cases: [(IOError, NIOHTTPServerAdapter.BindFailure)] = [
            (IOError(winsock: 10048, reason: "bind"), .addressInUse),
            (IOError(winsock: 10013, reason: "bind"), .noPermission),
            (IOError(winsock: 10049, reason: "bind"), .addressNotAvailable),
            (IOError(winsock: 10061, reason: "bind"), .other)
        ]
        #else
        let cases: [(IOError, NIOHTTPServerAdapter.BindFailure)] = [
            (IOError(errnoCode: EADDRINUSE, reason: "bind"), .addressInUse),
            (IOError(errnoCode: EACCES, reason: "bind"), .noPermission),
            (IOError(errnoCode: EADDRNOTAVAIL, reason: "bind"), .addressNotAvailable),
            (IOError(errnoCode: ECONNREFUSED, reason: "bind"), .other)
        ]
        #endif
        for (error, failure) in cases {
            #expect(NIOHTTPServerAdapter.BindFailure(error) == failure, "\(error)")
        }
    }

    @Test("A second server on a port in use fails with \"already in use\"")
    func portInUseIsReported() async throws {
        let occupant = HTTPSSETransport(host: "127.0.0.1", port: 0)
        try await occupant.start()
        let transport = HTTPSSETransport(host: "127.0.0.1", port: occupant.port)
        do {
            try await transport.start()
            Issue.record("start() succeeded on a port another server listens on")
            try await transport.stop()
        } catch let TransportError.bindingFailed(message) {
            #expect(message.contains("Port \(occupant.port) is already in use on 127.0.0.1"), "\(message)")
        } catch {
            Issue.record("start() threw \(error) instead of TransportError.bindingFailed")
        }
        try await occupant.stop()
    }

    #if canImport(Darwin) || os(Windows)
    /// Darwin and Windows let another socket bind `127.0.0.1` beside a listening
    /// wildcard on the same port. Linux refuses that bind (see
    /// ``MCPHTTPEngine/additionalHosts``), so it never meets such a port.
    @Test("Port 0 moves to another port when the additional host's address is taken on the first one")
    func takenEphemeralPortIsReplaced() async throws {
        let transport = HTTPSSETransport(host: "::", port: 0)
        transport.additionalHosts = ["127.0.0.1"]
        let adapter = NIOHTTPServerAdapter(engine: transport, logger: transport.logger)
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let shadow = HTTPTransportBox<(any Channel)?>(nil)
        let port: Int
        do {
            port = try await adapter.start(primaryHostBound: { port in
                // The wildcard has the port the kernel picked; take the loopback address on it.
                guard shadow.value == nil else { return }
                shadow.value = try? Self.shadowBootstrap(group).bind(host: "127.0.0.1", port: port).wait()
            })
        } catch {
            await Self.close(shadow.value, group: group)
            throw error
        }
        let takenPort = shadow.value?.localAddress?.port
        let holdsLoopback = await !Self.canBind(host: "127.0.0.1", port: port, group: group)
        try await adapter.shutdown()
        await Self.close(shadow.value, group: group)

        let taken = try #require(takenPort, "The shadowing listener bound the first port")
        #expect(port != taken)
        #expect(holdsLoopback, "The server holds 127.0.0.1 on port \(port)")
    }

    /// Binds the way a shadowing process would, with `SO_REUSEADDR`.
    private static func shadowBootstrap(_ group: any EventLoopGroup) -> ServerBootstrap {
        ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
    }

    /// Whether a shadowing listener could bind `host:port` now; it is closed again.
    private static func canBind(host: String, port: Int, group: any EventLoopGroup) async -> Bool {
        guard let listener = try? await shadowBootstrap(group).bind(host: host, port: port).get() else {
            return false
        }
        try? await listener.close()
        return true
    }

    private static func close(_ shadow: (any Channel)?, group: MultiThreadedEventLoopGroup) async {
        try? await shadow?.close()
        try? await group.shutdownGracefully()
    }
    #endif
}
#endif
