//
//  AsyncAuthorizationHandlerTests.swift
//  SwiftMCP
//
//  HTTPSSETransport.asyncAuthorizationHandler: a server's own credentials checked
//  with an awaiting handler, with or without OAuth configuration.
//

#if Server
import Foundation
import Testing
@testable import SwiftMCP

@Suite("Async authorization handler", .tags(.unit))
struct AsyncAuthorizationHandlerTests {
    typealias Fixture = OAuthResourceServerTests

    /// A handler accepting the server's own key or a JWT the issuer signed.
    static func handler(validator: JWTTokenValidator) -> HTTPSSETransport.AsyncAuthorizationHandler {
        { token in
            if token == "own-key" {
                return .authorized
            }
            return await validator.validate(token) ? .authorized : .unauthorized("unknown token")
        }
    }

    static func validator(seededWith signer: Fixture.Signer) async -> JWTTokenValidator {
        let validator = JWTTokenValidator(
            expectedIssuer: Fixture.issuer.absoluteString,
            expectedAudience: Fixture.resource.absoluteString,
            expectedType: "at+jwt",
            jwksURL: Fixture.jwksURL
        )
        await validator.jwksCache.seed(signer.keySet, for: Fixture.jwksURL)
        return validator
    }

    @Test("Without OAuth configuration, tokens are checked by the async handler, not the sync one")
    func asyncHandlerWithoutOAuth() async throws {
        let signer = try Fixture.Signer()
        let transport = HTTPSSETransport(server: Calculator(), port: 0)
        transport.authorizationHandler = { _ in .unauthorized("the sync handler must not be consulted") }
        transport.asyncAuthorizationHandler = Self.handler(validator: await Self.validator(seededWith: signer))

        #expect(await transport.validateNewToken(try signer.token()))
        #expect(await transport.validateNewToken("own-key"))
        #expect(await transport.validateNewToken(try Fixture.Signer().token()) == false)
        #expect(await transport.validateNewToken("stranger") == false)

        guard case .unauthorized = await transport.authorize(nil, sessionID: nil) else {
            Issue.record("a request without a token goes to the async handler, which refuses it")
            return
        }

        let sessionID = UUID()
        let session = await transport.sessionManager.session(id: sessionID)
        let token = try signer.token()
        guard case .authorized = await transport.authorize(token, sessionID: sessionID) else {
            Issue.record("a signed JWT must bind to the session")
            return
        }
        #expect(await session.accessToken == token)

        // A refreshed token for the same subject is rebound, as with the sync handler.
        let refreshed = try signer.token()
        guard case .authorized = await transport.authorize(refreshed, sessionID: sessionID) else {
            Issue.record("a refreshed, valid token must be accepted on the same session")
            return
        }
        #expect(await session.accessToken == refreshed)
    }

    @Test("Without a token or OAuth configuration, the async handler decides")
    func asyncHandlerDecidesWithoutToken() async throws {
        let transport = HTTPSSETransport(server: Calculator(), port: 0)
        transport.authorizationHandler = { _ in .unauthorized("the sync handler must not be consulted") }
        transport.asyncAuthorizationHandler = { token in token == nil ? .authorized : .unauthorized("no") }

        guard case .authorized = await transport.authorize(nil, sessionID: nil) else {
            Issue.record("the async handler authorizes a request without a token")
            return
        }
        guard case .authorized = await transport.authorize(nil, sessionID: UUID()) else {
            Issue.record("the async handler authorizes a session request without a token")
            return
        }
    }

    @Test("With OAuth fallback, a token the provider refuses goes to the async handler")
    func asyncHandlerAsOAuthFallback() async throws {
        let transport = HTTPSSETransport(server: Calculator(), port: 0)
        transport.oauthConfiguration = Fixture.configuration(fallsBack: true, tokenValidator: { _ in false })
        transport.authorizationHandler = { _ in .unauthorized("the sync handler must not be consulted") }
        transport.asyncAuthorizationHandler = { token in token == "own-key" ? .authorized : .unauthorized("no") }

        #expect(await transport.validateNewToken("own-key"))
        #expect(await transport.validateNewToken("stranger") == false)
    }
}
#endif
