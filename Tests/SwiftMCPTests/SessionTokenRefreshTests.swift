//
//  SessionTokenRefreshTests.swift
//  SwiftMCP
//
//  A session whose client refreshed its access token: the new token is validated
//  and rebound, unless it is invalid or names another subject.
//

#if Server
import Foundation
import Testing
@testable import SwiftMCP

@Suite("Session token refresh", .tags(.unit))
struct SessionTokenRefreshTests {
    @Test("A session rebinds a refreshed token for the same subject once it validates")
    func sessionRebindsRefreshedToken() async throws {
        let transport = HTTPSSETransport(server: Calculator(), port: 0)
        transport.authorizationHandler = { token in token == "stranger" ? .unauthorized("unknown") : .authorized }
        let signer = try OAuthResourceServerTests.Signer()
        let sessionID = UUID()
        let session = await transport.sessionManager.session(id: sessionID)

        guard case .authorized = await transport.authorize(try signer.token(), sessionID: sessionID) else {
            Issue.record("the first token must bind to the session")
            return
        }
        let refreshed = try signer.token()
        guard case .authorized = await transport.authorize(refreshed, sessionID: sessionID) else {
            Issue.record("a refreshed, valid token must be accepted on the same session")
            return
        }
        #expect(await session.accessToken == refreshed)

        guard case .unauthorized = await transport.authorize("stranger", sessionID: sessionID) else {
            Issue.record("an invalid token must still be refused")
            return
        }
        #expect(await session.accessToken == refreshed)

        guard case .unauthorized = await transport.authorize(nil, sessionID: sessionID) else {
            Issue.record("a request without a token must still be refused")
            return
        }
    }

    @Test("An opaque token replaces a session's token only when both subjects are known")
    func opaqueTokenNeedsKnownSubject() async throws {
        let transport = HTTPSSETransport(server: Calculator(), port: 0)
        transport.authorizationHandler = { _ in .authorized }
        let sessionID = UUID()
        let session = await transport.sessionManager.session(id: sessionID)

        guard case .authorized = await transport.authorize("first", sessionID: sessionID) else {
            Issue.record("the first token must bind to the session")
            return
        }
        guard case .unauthorized = await transport.authorize("another-key", sessionID: sessionID) else {
            Issue.record("an opaque token without a known subject must not take over the session")
            return
        }
        #expect(await session.accessToken == "first")

        // The same key, still valid after its binding expired, is rebound with a fresh expiry.
        await session.setAccessTokenExpiry(Date().addingTimeInterval(-1))
        guard case .authorized = await transport.authorize("first", sessionID: sessionID) else {
            Issue.record("the session's own token must be rebound after its binding expires")
            return
        }
        #expect((await session.accessTokenExpiry ?? .distantPast) > Date())

        // The session's user info names the subject of its opaque token.
        await session.setUserInfo(try JSONDecoder().decode(UserInfo.self, from: Data(#"{"sub":"owner"}"#.utf8)))
        let signer = try OAuthResourceServerTests.Signer()
        guard case .unauthorized = await transport.authorize(
            try signer.token(subject: "someone-else"), sessionID: sessionID) else {
            Issue.record("a token for another subject must not take over the session")
            return
        }
        let refreshed = try signer.token()
        guard case .authorized = await transport.authorize(refreshed, sessionID: sessionID) else {
            Issue.record("a token for the session's subject must be accepted")
            return
        }
        #expect(await session.accessToken == refreshed)
    }

    @Test("A refreshed JWT rebinds with its own exp, but not for another subject")
    func sessionRebindKeepsSubject() async throws {
        let transport = HTTPSSETransport(server: Calculator(), port: 0)
        transport.oauthConfiguration = OAuthResourceServerTests.configuration(tokenValidator: { _ in true })
        let signer = try OAuthResourceServerTests.Signer()
        let sessionID = UUID()
        let session = await transport.sessionManager.session(id: sessionID)
        let firstExpiry = Date(timeIntervalSince1970: Double(Int(Date().timeIntervalSince1970) + 600))
        let refreshedExpiry = firstExpiry.addingTimeInterval(3600)

        await session.setAccessToken(try signer.token(expires: firstExpiry))
        await session.setAccessTokenExpiry(firstExpiry)

        let refreshed = try signer.token(expires: refreshedExpiry)
        guard case .authorized = await transport.authorize(refreshed, sessionID: sessionID) else {
            Issue.record("a refreshed token for the same subject must be accepted")
            return
        }
        #expect(await session.accessToken == refreshed)
        #expect(await session.accessTokenExpiry == refreshedExpiry)

        let other = try signer.token(subject: "someone-else")
        guard case .unauthorized = await transport.authorize(other, sessionID: sessionID) else {
            Issue.record("a token for another subject must not take over the session")
            return
        }
        #expect(await session.accessToken == refreshed)
    }
}
#endif
