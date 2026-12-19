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
    @Test("A session rebinds a refreshed token once it validates")
    func sessionRebindsRefreshedToken() async throws {
        let transport = HTTPSSETransport(server: Calculator(), port: 0)
        transport.authorizationHandler = { token in
            token == "first" || token == "refreshed" ? .authorized : .unauthorized("unknown")
        }
        let sessionID = UUID()
        let session = await transport.sessionManager.session(id: sessionID)

        guard case .authorized = await transport.authorize("first", sessionID: sessionID) else {
            Issue.record("the first token must bind to the session")
            return
        }
        guard case .authorized = await transport.authorize("refreshed", sessionID: sessionID) else {
            Issue.record("a refreshed, valid token must be accepted on the same session")
            return
        }
        #expect(await session.accessToken == "refreshed")

        guard case .unauthorized = await transport.authorize("stranger", sessionID: sessionID) else {
            Issue.record("an invalid token must still be refused")
            return
        }
        #expect(await session.accessToken == "refreshed")

        guard case .unauthorized = await transport.authorize(nil, sessionID: sessionID) else {
            Issue.record("a request without a token must still be refused")
            return
        }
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
