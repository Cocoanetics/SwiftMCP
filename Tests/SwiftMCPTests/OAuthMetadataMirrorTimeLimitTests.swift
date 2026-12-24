//
//  OAuthMetadataMirrorTimeLimitTests.swift
//  SwiftMCP
//
//  The mirror of an external issuer's metadata answers 502 at its own time limit,
//  wherever the issuer stalls: on the connection attempt, before its response or
//  inside the body.
//

#if Server
import Foundation
import HTTPTypes
import Testing
@testable import SwiftMCP

@Suite("OAuth metadata mirror time limit", .tags(.unit), .loopbackShared, .timeLimit(.minutes(1)))
struct OAuthMetadataMirrorTimeLimitTests {
    private static let path = "/.well-known/oauth-authorization-server"

    private static func mirror(of issuer: URL) -> HTTPSSETransport {
        let transport = HTTPSSETransport(server: Calculator(), port: 0)
        transport.oauthConfiguration = OAuthModeTests.external(issuer: issuer, mirror: true)
        return transport
    }

    /// Expects the mirror to give up on `issuer` at a short limit: not before, which
    /// would mean that the issuer did not stall, and not at the 60 s `URLRequest`
    /// allows by default.
    private static func expectBadGatewayAtLimit(from issuer: URL) async throws {
        let start = ProcessInfo.processInfo.systemUptime
        let response = try await mirror(of: issuer).handleMirroredAuthorizationServerMetadata(
            request: OAuthModeTests.request(.get, path), timeLimit: 0.5)
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        #expect(response.status == .badGateway)
        #expect(elapsed > 0.4 && elapsed < 30)
    }

    /// Runs `body` against an issuer that sends its document one blank at a time and
    /// never finishes, so that no gap is ever long enough for an idle timeout.
    /// `sending` yields once the response has begun, `dropped` ends once the client
    /// has closed the connection.
    private static func withTricklingIssuer(
        _ body: (_ issuer: URL, _ sending: AsyncStream<Void>, _ dropped: AsyncStream<Void>) async throws -> Void
    ) async throws {
        let sending = AsyncStream<Void>.makeStream()
        let dropped = AsyncStream<Void>.makeStream()
        let issuer = HTTPSSETransport(host: "127.0.0.1", port: 0)
        issuer.addRoute(.get, path, handler: { _ in
            let blanks = AsyncStream<Data>(unfolding: {
                sending.continuation.yield(())
                try? await Task.sleep(nanoseconds: 20_000_000)
                return Data(" ".utf8)
            }, onCancel: { dropped.continuation.finish() })
            return HTTPRouteResponse(status: .ok, headerFields: [.contentType: "application/json"], body: blanks)
        })
        try await issuer.start()
        do {
            try await body(URL(string: "http://127.0.0.1:\(issuer.port)")!, sending.stream, dropped.stream)
            try await issuer.stop()
        } catch {
            try? await issuer.stop()
            throw error
        }
    }

    @Test("An issuer that swallows the connection attempt is given up at the limit")
    func unreachableIssuer() async throws {
        let endpoint = try SilentEndpoint()
        defer { endpoint.stop() }
        try await Self.expectBadGatewayAtLimit(from: endpoint.url)
    }

    @Test("An issuer that accepts the request and never answers is given up at the limit")
    func silentIssuer() async throws {
        let silence = AsyncStream<Never>.makeStream()
        let issuer = HTTPSSETransport(host: "127.0.0.1", port: 0)
        issuer.addRoute(.get, Self.path, handler: { _ in
            for await _ in silence.stream {}
            return HTTPRouteResponse<Data?>(status: .ok, body: nil)
        })
        try await issuer.start()
        do {
            try await Self.expectBadGatewayAtLimit(from: URL(string: "http://127.0.0.1:\(issuer.port)")!)
            silence.continuation.finish()
            try await issuer.stop()
        } catch {
            silence.continuation.finish()
            try? await issuer.stop()
            throw error
        }
    }

    @Test("An issuer that trickles its document is cut off at the limit")
    func tricklingIssuer() async throws {
        try await Self.withTricklingIssuer { issuer, _, dropped in
            try await Self.expectBadGatewayAtLimit(from: issuer)
            // The fetch must end with the answer, not go on in the background.
            for await _ in dropped {}
        }
    }

    @Test("Cancelling a mirrored request ends its fetch")
    func cancelledRequest() async throws {
        try await Self.withTricklingIssuer { issuer, sending, dropped in
            let request = Task {
                try await Self.mirror(of: issuer).handleMirroredAuthorizationServerMetadata(
                    request: OAuthModeTests.request(.get, Self.path), timeLimit: 600)
            }
            for await _ in sending { break }
            request.cancel()
            let response = try await request.value
            #expect(response.status == .badGateway)
            for await _ in dropped {}
        }
    }
}
#endif
