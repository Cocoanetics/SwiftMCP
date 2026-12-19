//
//  OAuthUserInfoTests.swift
//  SwiftMCP
//
//  When a session binds a token, the issuer's userinfo endpoint sees only tokens OAuth
//  accepted, and only in proxy mode: a credential the server's own handler accepted stays
//  on the server, and an external authorization server is not assumed to serve userinfo.
//

#if Server
import Foundation
import HTTPTypes
import Testing
@testable import SwiftMCP

@Suite("OAuth userinfo requests", .tags(.unit))
struct OAuthUserInfoTests {
    /// The bearer tokens an issuer's `/userinfo` endpoint received.
    actor Recorder {
        private(set) var userInfoTokens: [String] = []

        func record(_ authorization: String?) {
            userInfoTokens.append(authorization ?? "")
        }
    }

    /// A local issuer that records every `/userinfo` request and introspects
    /// `<subject>-<n>` tokens as active for `<subject>`.
    static func withIssuer(_ body: (URL, Recorder) async throws -> Void) async throws {
        let recorder = Recorder()
        let issuer = HTTPSSETransport(host: "127.0.0.1", port: 0)
        issuer.addRoute(.get, "/userinfo", handler: { request in
            await recorder.record(request.headerFields[.authorization])
            return HTTPRouteResponse<Data?>(status: .ok, headerFields: [.contentType: "application/json"],
                                            body: Data(#"{"sub":"from-userinfo"}"#.utf8))
        })
        issuer.addRoute(.post, "/introspect", handler: { request in
            let form = request.body.flatMap { String(bytes: $0, encoding: .utf8) } ?? ""
            let token = form.hasPrefix("token=") ? String(form.dropFirst("token=".count)) : ""
            let subject = token.split(separator: "-").first.map(String.init) ?? ""
            let json = try JSONSerialization.data(withJSONObject: ["active": true, "sub": subject])
            return HTTPRouteResponse<Data?>(status: .ok, headerFields: [.contentType: "application/json"], body: json)
        })
        try await issuer.start()
        do {
            try await body(URL(string: "http://127.0.0.1:\(issuer.port)")!, recorder)
            try await issuer.stop()
        } catch {
            try? await issuer.stop()
            throw error
        }
    }

    /// A transport whose OAuth validation accepts only `oauth-token` and whose own
    /// handler accepts the local keys `local-key` and `other-local-key`.
    static func transport(issuer: URL, mode: OAuthConfiguration.Mode) -> HTTPSSETransport {
        let transport = HTTPSSETransport(server: Calculator(), port: 0)
        transport.oauthConfiguration = OAuthConfiguration(
            issuer: issuer,
            authorizationEndpoint: issuer.appendingPathComponent("authorize"),
            tokenEndpoint: issuer.appendingPathComponent("token"),
            fallsBackToAuthorizationHandler: true,
            mode: mode,
            tokenValidator: { $0 == "oauth-token" })
        transport.authorizationHandler = { token in
            token == "local-key" || token == "other-local-key" ? .authorized : .unauthorized("unknown")
        }
        return transport
    }

    @Test("A local credential accepted by the fallback handler never reaches userinfo",
          arguments: [OAuthConfiguration.Mode.proxy, .externalAuthorizationServer])
    func fallbackCredentialStaysLocal(mode: OAuthConfiguration.Mode) async throws {
        try await Self.withIssuer { issuer, recorder in
            let transport = Self.transport(issuer: issuer, mode: mode)

            // Initial binding through the authorization check.
            let sessionID = UUID()
            let session = await transport.sessionManager.session(id: sessionID)
            guard case .authorized = await transport.authorize("local-key", sessionID: sessionID) else {
                Issue.record("the fallback handler must accept the local key")
                return
            }
            #expect(await session.accessToken == "local-key")

            // Another local key on the same session has no subject the server may ask the issuer for.
            guard case .unauthorized = await transport.authorize("other-local-key", sessionID: sessionID) else {
                Issue.record("a local key without a known subject must not take over the session")
                return
            }

            // Initial binding through the session route helper.
            let routedID = UUID()
            let routed = await transport.sessionManager.session(id: routedID)
            await transport.bindBearerTokenIfNeeded("local-key", to: routedID)
            #expect(await routed.accessToken == "local-key")
            #expect(await routed.userInfo == nil)

            #expect(await recorder.userInfoTokens.isEmpty)
        }
    }

    @Test("Proxy mode fetches the user info of a token OAuth accepted")
    func proxyFetchesUserInfoForOAuthToken() async throws {
        try await Self.withIssuer { issuer, recorder in
            let transport = Self.transport(issuer: issuer, mode: .proxy)
            let sessionID = UUID()
            let session = await transport.sessionManager.session(id: sessionID)

            guard case .authorized = await transport.authorize("oauth-token", sessionID: sessionID) else {
                Issue.record("OAuth validation must accept the token")
                return
            }
            #expect(await session.userInfo?.sub == "from-userinfo")
            #expect(await recorder.userInfoTokens == ["Bearer oauth-token"])
        }
    }

    @Test("External mode keeps a session across refreshed opaque tokens by their introspected subject")
    func externalRebindsIntrospectedSubject() async throws {
        try await Self.withIssuer { issuer, recorder in
            let transport = HTTPSSETransport(server: Calculator(), port: 0)
            transport.oauthConfiguration = OAuthConfiguration(
                issuer: issuer,
                authorizationEndpoint: issuer.appendingPathComponent("authorize"),
                tokenEndpoint: issuer.appendingPathComponent("token"),
                introspectionEndpoint: issuer.appendingPathComponent("introspect"),
                mode: .externalAuthorizationServer)
            let sessionID = UUID()
            let session = await transport.sessionManager.session(id: sessionID)

            guard case .authorized = await transport.authorize("alice-1", sessionID: sessionID) else {
                Issue.record("introspection must accept the first token")
                return
            }
            guard case .authorized = await transport.authorize("alice-2", sessionID: sessionID) else {
                Issue.record("a refreshed token for the same subject must keep the session")
                return
            }
            #expect(await session.accessToken == "alice-2")

            guard case .unauthorized = await transport.authorize("bob-1", sessionID: sessionID) else {
                Issue.record("a token for another subject must not take over the session")
                return
            }
            #expect(await session.accessToken == "alice-2")
            #expect(await recorder.userInfoTokens.isEmpty)
        }
    }
}
#endif
