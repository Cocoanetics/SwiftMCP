//
//  ConnectionCloseTests.swift
//  SwiftMCP
//
//  A connection ends with the response to a request that does not keep it.
//

#if Server
import Foundation
import HTTPTypes
import NIOCore
import NIOPosix
import Testing
@testable import SwiftMCP

@Suite("Connection close", .tags(.unit), .loopbackShared, .timeLimit(.minutes(1)))
struct ConnectionCloseTests {
    @Test("The response to a request that does not keep the connection is complete and ends it",
          arguments: ["1.1\r\nConnection: close", "1.1\r\nConnection: x-other, Close", "1.0"], ["/whole", "/parts"])
    func closesAfterResponse(versionAndHeader: String, path: String) async throws {
        try await Self.withConnection { channel, received in
            try await Self.send("GET \(path) HTTP/\(versionAndHeader)", on: channel)
            #expect(await HTTPTransportTestHelpers.waitForCondition { !channel.isActive })

            let response = received.value.lowercased()
            #expect(response.hasPrefix("http/1.1 200"))
            #expect(response.contains("\r\nconnection: close\r\n"))
            #expect(!response.contains("keep-alive"))
            #expect(response.contains("first") && response.contains("last"))
        }
    }

    @Test("Other connections stay open for the next request", arguments: ["1.1", "1.0\r\nConnection: keep-alive"])
    func staysOpen(versionAndHeader: String) async throws {
        try await Self.withConnection { channel, received in
            for count in 1...3 {
                try await Self.send("GET /whole HTTP/\(versionAndHeader)", on: channel)
                #expect(await HTTPTransportTestHelpers.waitForCondition {
                    received.value.components(separatedBy: "last").count == count + 1
                })
            }
            #expect(channel.isActive)
            #expect(!received.value.lowercased().contains("connection: close"))
        }
    }

    /// Runs `body` with a connection to a server that has a route with a whole response and one
    /// that sends its response in parts. `received` collects what comes back.
    private static func withConnection(
        _ body: (_ channel: any Channel, _ received: Received) async throws -> Void
    ) async throws {
        let server = HTTPSSETransport(host: "127.0.0.1", port: 0)
        server.addRoute(.get, "/whole", handler: { _ in
            HTTPRouteResponse<Data?>(status: .ok, body: Data("first last".utf8))
        })
        server.addRoute(.get, "/parts", handler: { _ in
            let (parts, continuation) = AsyncStream<Data>.makeStream()
            continuation.yield(Data("first".utf8))
            continuation.yield(Data("last".utf8))
            continuation.finish()
            return HTTPRouteResponse(status: .ok, headerFields: [.connection: "keep-alive"], body: parts)
        })
        try await server.start()
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let received = Received()
        do {
            let channel = try await ClientBootstrap(group: group)
                .channelInitializer { $0.pipeline.addHandler(HTTPResponseBytes(bytes: received.bytes)) }
                .connect(host: "127.0.0.1", port: server.port).get()
            try await body(channel, received)
            try? await channel.close().get()
        } catch {
            try? await group.shutdownGracefully()
            try? await server.stop()
            throw error
        }
        try await group.shutdownGracefully()
        try await server.stop()
    }

    private static func send(_ start: String, on channel: any Channel) async throws {
        try await channel.writeAndFlush(channel.allocator.buffer(string: "\(start)\r\nHost: 127.0.0.1\r\n\r\n")).get()
    }

    private struct Received: Sendable {
        let bytes = HTTPTransportBox(Data())
        var value: String { String(bytes: bytes.value, encoding: .utf8) ?? "" }
    }
}
#endif
