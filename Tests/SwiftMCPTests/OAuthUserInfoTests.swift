//
//  OAuthUserInfoTests.swift
//  SwiftMCP
//
//  When a session binds a token, the issuer's userinfo endpoint sees only tokens OAuth
//  accepted, and only in proxy mode: a credential the server's own handler accepted stays
//  on the server, and an external authorization server is not assumed to serve userinfo.
//  An issuer that does not answer then is asked again with a later request.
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

    /// What the userinfo requests behind a test's authorizations did, for its failure messages.
    /// Authorizations are numbered, so that no token gets into the description.
    struct UserInfoTrace: Sendable, CustomStringConvertible {
        let transport: HTTPSSETransport
        let sessionID: UUID
        let recorder: Recorder
        private let observed = HTTPTransportBox<[UserInfoRequestDiagnostic]>([])
        private let steps = HTTPTransportBox<[String]>([])

        init(transport: HTTPSSETransport, sessionID: UUID, recorder: Recorder) {
            self.transport = transport
            self.sessionID = sessionID
            self.recorder = recorder
        }

        var events: [UserInfoRequestDiagnostic] { observed.value }
        var description: String { steps.value.joined(separator: "\n") }

        func accepts(_ token: String) async -> Bool {
            let eventsBefore = events.count
            let receiptsBefore = await recorder.userInfoTokens.count
            let start = ProcessInfo.processInfo.systemUptime
            let accepted = await UserInfoRequestDiagnostic.$observer.withValue({ event in
                observed.modify { $0.append(event) }
            }, operation: {
                await transport.accepts(token, sessionID: sessionID)
            })
            let elapsed = ProcessInfo.processInfo.systemUptime - start
            let receipts = await recorder.userInfoTokens.count - receiptsBefore
            let stepEvents = Array(events.dropFirst(eventsBefore))
            steps.modify {
                $0.append("""
                    authorization \($0.count + 1): elapsed=\(elapsed)s, \
                    fixture receipts=\(receipts), events=\(stepEvents)
                    """)
            }
            return accepted
        }
    }

    /// A local issuer that records every `/userinfo` request, answers it with `status`, and
    /// introspects `<subject>-<n>` tokens as active for `<subject>`.
    static func withIssuer(
        userInfoStatus status: HTTPTransportBox<HTTPResponse.Status> = HTTPTransportBox(.ok),
        _ body: (URL, Recorder) async throws -> Void
    ) async throws {
        let recorder = Recorder()
        let issuer = HTTPSSETransport(host: "127.0.0.1", port: 0)
        issuer.addRoute(.get, "/userinfo", handler: { request in
            await recorder.record(request.headerFields[.authorization])
            return HTTPRouteResponse<Data?>(status: status.value, headerFields: [.contentType: "application/json"],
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

    /// A transport whose OAuth validation accepts only tokens that begin with `oauth-token`
    /// and whose own handler accepts the local keys `local-key` and `other-local-key`.
    static func transport(issuer: URL, mode: OAuthConfiguration.Mode) -> HTTPSSETransport {
        let transport = HTTPSSETransport(server: Calculator(), port: 0)
        transport.oauthConfiguration = OAuthConfiguration(
            issuer: issuer,
            authorizationEndpoint: issuer.appendingPathComponent("authorize"),
            tokenEndpoint: issuer.appendingPathComponent("token"),
            fallsBackToAuthorizationHandler: true,
            mode: mode,
            tokenValidator: { $0?.hasPrefix("oauth-token") == true })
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

    @Test("User info that was missing is there for a later request, and for a refreshed opaque token",
          arguments: [["oauth-token", "oauth-token-2"], ["oauth-token-2"]])
    func missingUserInfoIsFetchedLater(laterTokens: [String]) async throws {
        let status = HTTPTransportBox(HTTPResponse.Status.serviceUnavailable)
        try await Self.withIssuer(userInfoStatus: status) { issuer, recorder in
            let transport = Self.transport(issuer: issuer, mode: .proxy)
            let sessionID = UUID()
            let session = await transport.sessionManager.session(id: sessionID)
            let trace = UserInfoTrace(transport: transport, sessionID: sessionID, recorder: recorder)

            for _ in 0..<3 {
                #expect(await trace.accepts("oauth-token"), "\(trace)")
            }
            #expect(await session.userInfo == nil, "\(trace)")
            #expect(await recorder.userInfoTokens.count == 1, "not again within a minute\n\(trace)")

            await session.letUserInfoRetryBeDue()
            #expect(await trace.accepts("oauth-token"), "\(trace)")
            #expect(await recorder.userInfoTokens.count == 2, "still no answer\n\(trace)")

            status.value = .ok
            await session.letUserInfoRetryBeDue()
            for token in laterTokens {
                #expect(await trace.accepts(token), "\(trace)")
                #expect(await session.userID == "from-userinfo", "\(trace)")
            }
            #expect(await session.accessToken == "oauth-token-2", "\(trace)")
            // The first request and the retry are refused, the next two answered: one for the
            // missing user info and one for the refreshed token.
            #expect(trace.events == [.httpStatus(503), .httpStatus(503),
                                     .httpStatus(200), .decoded, .httpStatus(200), .decoded], "\(trace)")
        }
    }

    @Test("An issuer that refuses the token at its userinfo endpoint is not asked again",
          arguments: [HTTPResponse.Status.unauthorized, .forbidden, .notFound])
    func refusedUserInfo(status: HTTPResponse.Status) async throws {
        try await Self.withIssuer(userInfoStatus: HTTPTransportBox(status)) { issuer, recorder in
            let transport = Self.transport(issuer: issuer, mode: .proxy)
            let sessionID = UUID()
            let session = await transport.sessionManager.session(id: sessionID)

            #expect(await transport.accepts("oauth-token", sessionID: sessionID))
            await session.letUserInfoRetryBeDue()
            #expect(await transport.accepts("oauth-token", sessionID: sessionID))
            #expect(await recorder.userInfoTokens == ["Bearer oauth-token"])
        }
    }

    @Test("A local credential does not reach userinfo in place of the token whose user info is missing")
    func localCredentialAfterMissingUserInfo() async throws {
        let signer = try OAuthResourceServerTests.Signer()
        let oauthToken = try signer.token()
        let localToken = try signer.token(expires: Date().addingTimeInterval(7200))
        let status = HTTPTransportBox(HTTPResponse.Status.serviceUnavailable)
        try await Self.withIssuer(userInfoStatus: status) { issuer, recorder in
            let transport = HTTPSSETransport(server: Calculator(), port: 0)
            transport.oauthConfiguration = OAuthConfiguration(
                issuer: issuer,
                authorizationEndpoint: issuer.appendingPathComponent("authorize"),
                tokenEndpoint: issuer.appendingPathComponent("token"),
                fallsBackToAuthorizationHandler: true,
                tokenValidator: { $0 == oauthToken })
            transport.authorizationHandler = { $0 == localToken ? .authorized : .unauthorized("unknown") }
            let sessionID = UUID()
            let session = await transport.sessionManager.session(id: sessionID)

            #expect(await transport.accepts(oauthToken, sessionID: sessionID))
            // The same subject, so the session takes it over.
            #expect(await transport.accepts(localToken, sessionID: sessionID))
            #expect(await session.accessToken == localToken)

            status.value = .ok
            await session.letUserInfoRetryBeDue()
            #expect(await transport.accepts(localToken, sessionID: sessionID))
            #expect(await recorder.userInfoTokens == ["Bearer \(oauthToken)"])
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

private extension HTTPSSETransport {
    func accepts(_ token: String, sessionID: UUID) async -> Bool {
        if case .authorized = await authorize(token, sessionID: sessionID) { true } else { false }
    }
}

private extension Session {
    /// As if a minute had passed since the issuer was last asked for the user info.
    func letUserInfoRetryBeDue() {
        userInfoRetry?.date = .distantPast
    }
}
#endif
