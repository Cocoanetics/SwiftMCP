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
        preparedUserInfoResponses: HTTPTransportBox<Int> = HTTPTransportBox(0),
        userInfoStatus: HTTPResponse.Status = .ok,
        userInfoBody: String? = nil,
        stallUserInfo: Bool = false,
        validationTimeLimit: TimeInterval = 10,
        _ body: (_ proxy: HTTPSSETransport, _ issuer: HTTPSSETransport, _ cookies: HTTPTransportBox<[String?]>)
            async throws -> Void
    ) async throws {
        let cookies = HTTPTransportBox<[String?]>([])
        let issuer = HTTPSSETransport(host: "127.0.0.1", port: 0)
        issuer.addRoute(.get, "/userinfo", handler: { request in
            cookies.modify { $0.append(request.headerFields[.cookie]) }
            if stallUserInfo {
                let never = AsyncStream<Never> { _ in }
                for await _ in never {}
            }
            preparedUserInfoResponses.modify { $0 += 1 }
            let user = request.headerFields[.authorization]?.dropFirst("Bearer ".count) ?? ""
            return HTTPRouteResponse<Data?>(
                status: userInfoStatus,
                headerFields: [
                    .contentType: "application/json", .cacheControl: "max-age=60",
                    .setCookie: "login=\(user); Path=/userinfo"
                ],
                body: Data((userInfoBody ?? #"{"sub":"\#(user)"}"#).utf8))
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
            validationTimeLimit: validationTimeLimit,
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

    private enum UserInfoOutcome: Equatable, Sendable {
        case matched, missing, wrongSubject
    }

    private static func userInfoOutcome(
        token: String, configuration: OAuthConfiguration
    ) async -> (outcome: UserInfoOutcome, diagnostics: [UserInfoRequestDiagnostic]) {
        let diagnostics = HTTPTransportBox<[UserInfoRequestDiagnostic]>([])
        let info = await UserInfoRequestDiagnostic.$observer.withValue({ event in
            diagnostics.modify { $0.append(event) }
        }, operation: {
            // Keep the public API under test, including its conversion of errors to nil.
            await configuration.fetchUserInfo(token: token)
        })
        let outcome: UserInfoOutcome = info.map { $0.sub == token ? .matched : .wrongSubject } ?? .missing
        return (outcome, diagnostics.value)
    }

    @Test("The server's own request for user info does not take the cached answer for another token")
    func userInfoOfEachToken() async throws {
        let prepared = HTTPTransportBox(0)
        try await Self.withProxy(preparedUserInfoResponses: prepared) { proxy, _, cookies in
            let configuration = try #require(proxy.oauthConfiguration)
            for (index, token) in ["alice", "bob"].enumerated() {
                let before = cookies.value.count, preparedBefore = prepared.value
                let start = ProcessInfo.processInfo.systemUptime
                let result = await Self.userInfoOutcome(token: token, configuration: configuration)
                let elapsed = ProcessInfo.processInfo.systemUptime - start
                let received = cookies.value.count - before
                // Preparing a response is not proof that its bytes were sent or read.
                let responses = prepared.value - preparedBefore
                #expect(result.outcome == .matched,
                        """
                        userinfo request \(index + 1): elapsed=\(elapsed)s, fixture receipts=\(received), \
                        responses prepared=\(responses), events=\(result.diagnostics)
                        """)
            }
            #expect(cookies.value.count == 2, "each token gets an answer of its own")
        }
    }

    @Test("Userinfo diagnostics distinguish refusal, malformed JSON, wrong subject and timeout",
          arguments: [0, 1, 2, 3, 4])
    func userInfoFailureDiagnostics(scenario: Int) async throws {
        let expected: UserInfoOutcome = [.missing, .missing, .wrongSubject, .missing, .missing][scenario]
        let events: [[UserInfoRequestDiagnostic]] = [
            [.httpStatus(401)], [.httpStatus(200), .decodingFailed],
            [.httpStatus(200), .decoded], [.transportError(URLError.timedOut.rawValue)], [.httpStatus(503)]
        ]
        try await Self.withProxy(
            userInfoStatus: scenario == 0 ? .unauthorized : (scenario == 4 ? .serviceUnavailable : .ok),
            userInfoBody: scenario == 1 ? "{" : #"{"sub":"other"}"#,
            stallUserInfo: scenario == 3,
            validationTimeLimit: scenario == 3 ? 0.5 : 10
        ) { proxy, _, cookies in
            let configuration = try #require(proxy.oauthConfiguration)
            let result = await Self.userInfoOutcome(token: "fixture", configuration: configuration)
            #expect(result.outcome == expected)
            #expect(result.diagnostics == events[scenario])
            if scenario != 3 {
                #expect(cookies.value.count == 1, "one attempt, without retries")
            } else {
                #expect(cookies.value.count <= 1, "timeout may precede fixture receipt")
            }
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
