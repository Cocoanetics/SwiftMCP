//
//  BearerChallengeProviderTests.swift
//  SwiftMCP
//
//  HTTPSSETransport.bearerChallengeProvider: a per-request 401 challenge, with or
//  without OAuth configuration.
//

#if Server
import Foundation
import HTTPTypes
import Testing
@testable import SwiftMCP

@Suite("Bearer challenge provider", .tags(.unit))
struct BearerChallengeProviderTests {
    typealias Fixture = OAuthResourceServerTests

    @Test("A challenge provider chooses the challenge per request, without OAuth configuration")
    func challengeProviderWithoutOAuth() async throws {
        let transport = HTTPSSETransport(server: Calculator(), port: 0)
        transport.authorizationHandler = { _ in .unauthorized("no") }
        transport.bearerChallengeProvider = { request, tokenPresented in
            guard request.header("Host") == "mcp.example.test" else { return nil }
            return tokenPresented ? #"Bearer error="invalid_token""# : "Bearer"
        }

        let publicResponse = try await transport.handleStreamableHTTP(
            request: Fixture.request(.post, "/mcp", body: Fixture.initialize))
        #expect(publicResponse.status == .unauthorized)
        #expect(publicResponse.headerFields[.wwwAuthenticate] == "Bearer")
        #expect(publicResponse.headerFields[.accessControlExposeHeaders]?.contains("WWW-Authenticate") == true)

        let rejected = try await transport.handleStreamableHTTP(
            request: Fixture.request(.post, "/mcp", token: "forged", body: Fixture.initialize))
        #expect(rejected.headerFields[.wwwAuthenticate] == #"Bearer error="invalid_token""#)

        let local = try await transport.handleStreamableHTTP(
            request: Fixture.request(.post, "/mcp", host: "127.0.0.1:8080", body: Fixture.initialize))
        #expect(local.status == .unauthorized)
        #expect(local.headerFields[.wwwAuthenticate] == nil)
        #expect(transport.buildRouter().match(method: .get, path: "/authorize") == nil)
    }

    @Test("A challenge provider replaces the OAuth-derived challenge, and nil sends none")
    func challengeProviderOverridesOAuth() async throws {
        let transport = HTTPSSETransport(server: Calculator(), port: 0)
        transport.oauthConfiguration = Fixture.configuration(tokenValidator: { _ in false })
        transport.bearerChallengeProvider = { _, _ in nil }

        let response = try await transport.handleStreamableHTTP(
            request: Fixture.request(.post, "/mcp", body: Fixture.initialize))

        #expect(response.status == .unauthorized)
        #expect(response.headerFields[.wwwAuthenticate] == nil)
    }
}
#endif
