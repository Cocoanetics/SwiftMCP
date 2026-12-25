//
//  OAuthForwardingTests.swift
//  SwiftMCP
//
//  Requests that the OAuth proxy forwards to the issuer leave nothing behind: no session
//  that stays open, and nothing of one client that gets to another.
//

#if Server
import Foundation
import HTTPTypes
import Testing
@testable import SwiftMCP

@Suite("OAuth forwarding", .tags(.unit), .loopbackShared, .timeLimit(.minutes(1)))
struct OAuthForwardingTests {
    /// Runs `body` with a proxy for a local issuer. The issuer's `/userinfo` names the bearer
    /// token as the user, sets a cookie, and lets the answer be cached. `cookies` collects
    /// what it got as `Cookie`, and `tokenRequests` the headers with which a token was requested.
    private static func withProxy(
        tokenRequests: HTTPTransportBox<[HTTPFields]> = HTTPTransportBox([]),
        _ body: (_ proxy: HTTPSSETransport, _ issuer: HTTPSSETransport, _ cookies: HTTPTransportBox<[String?]>)
            async throws -> Void
    ) async throws {
        let cookies = HTTPTransportBox<[String?]>([])
        let issuer = HTTPSSETransport(host: "127.0.0.1", port: 0)
        issuer.addRoute(.get, "/userinfo", handler: { request in
            cookies.modify { $0.append(request.headerFields[.cookie]) }
            let user = request.headerFields[.authorization]?.dropFirst("Bearer ".count) ?? ""
            return HTTPRouteResponse<Data?>(
                status: .ok,
                headerFields: [
                    .contentType: "application/json", .cacheControl: "max-age=60",
                    .setCookie: "login=\(user); Path=/userinfo"
                ],
                body: Data(#"{"sub":"\#(user)"}"#.utf8))
        })
        issuer.addRoute(.post, "/token", handler: { request in
            tokenRequests.modify { $0.append(request.headerFields) }
            return HTTPRouteResponse<Data?>(
                status: .ok, headerFields: [.contentType: "application/json"],
                body: Data(#"{"access_token":"alice","token_type":"Bearer"}"#.utf8))
        })
        try await issuer.start()
        let proxy = HTTPSSETransport(server: Calculator(), port: 0)
        let url = URL(string: "http://127.0.0.1:\(issuer.port)")!
        proxy.oauthConfiguration = OAuthConfiguration(
            issuer: url,
            authorizationEndpoint: url.appendingPathComponent("authorize"),
            tokenEndpoint: url.appendingPathComponent("token"),
            tokenValidator: { _ in true })
        do {
            try await body(proxy, issuer, cookies)
            try await issuer.stop()
        } catch {
            try? await issuer.stop()
            throw error
        }
    }

    private static func userInfo(of token: String, through proxy: HTTPSSETransport) async throws -> String? {
        let response = try await proxy.handleOAuthProxy(
            request: OAuthResourceServerTests.request(.get, "/userinfo", token: token))
        return response.body.flatMap { String(bytes: $0, encoding: .utf8) }
    }

    @Test("The sessions of forwarded requests end with them")
    func sessionsEnd() async throws {
        try await Self.withProxy { proxy, issuer, _ in
            for number in 0..<20 {
                let answer = try await Self.userInfo(of: "user-\(number)", through: proxy)
                #expect(answer == #"{"sub":"user-\#(number)"}"#)
            }
            // A session that nobody invalidates keeps its connection to the issuer.
            #expect(await HTTPTransportTestHelpers.waitForCondition { issuer.adapterConnectionCount == 0 })
        }
    }

    @Test("A client gets neither the cookies nor the cached answers of another")
    func clientsStayApart() async throws {
        try await Self.withProxy { proxy, _, cookies in
            let answers = [
                try await Self.userInfo(of: "alice", through: proxy), try await Self.userInfo(of: "bob", through: proxy)
            ]
            #expect(answers == [#"{"sub":"alice"}"#, #"{"sub":"bob"}"#])
            #expect(cookies.value == [nil, nil])
        }
    }

    @Test("The server's own request for user info does not take the cached answer for another token")
    func userInfoOfEachToken() async throws {
        try await Self.withProxy { proxy, _, cookies in
            let configuration = try #require(proxy.oauthConfiguration)
            #expect(await configuration.fetchUserInfo(token: "alice")?.sub == "alice")
            #expect(await configuration.fetchUserInfo(token: "bob")?.sub == "bob")
            #expect(cookies.value.count == 2, "each token gets an answer of its own")
        }
    }

    @Test("The issuer does not get the client's session ID, but its token is still bound to that session")
    func sessionID() async throws {
        let tokenRequests = HTTPTransportBox<[HTTPFields]>([])
        try await Self.withProxy(tokenRequests: tokenRequests) { proxy, _, _ in
            let session = UUID(), other = try #require(HTTPField.Name("X-Client"))
            let answer = try await proxy.handleOAuthProxy(request: HTTPRouteRequest(
                method: .post, uri: "/oauth/token", path: "/oauth/token",
                headerFields: [
                    .contentType: "application/x-www-form-urlencoded", .mcpSessionID: session.uuidString, other: "7"
                ],
                body: Data("grant_type=authorization_code".utf8), pathParams: [:], queryParams: []))

            let received = try #require(tokenRequests.value.first)
            #expect(received[.mcpSessionID] == nil)
            #expect(received[.contentType] == "application/x-www-form-urlencoded")
            #expect(received[other] == "7")
            #expect(answer.headerFields[.mcpSessionID] == session.uuidString)
            #expect(await proxy.sessionManager.session(forToken: "alice")?.id == session)
        }
    }
}
#endif
