//
//  OAuthResourceServerTests.swift
//  SwiftMCP
//
//  HTTPSSETransport as an OAuth protected resource (MCP authorization, RFC 9728):
//  metadata naming the authorization server, the bearer challenge on 401, audience
//  bound to the resource, keys from jwks_uri, session expiry from the token, and the
//  server's own credentials next to OAuth.
//

#if Server
import Foundation
import HTTPTypes
import Testing
import Crypto
import _CryptoExtras
@testable import SwiftMCP

@Suite("OAuth protected resource", .tags(.unit))
struct OAuthResourceServerTests {
    static let issuer = URL(string: "https://issuer.example.test")!
    static let jwksURL = URL(string: "https://issuer.example.test/keys/jwks.json")!
    static let resource = URL(string: "https://mcp.example.test/mcp")!
    static let kid = "resource-test-key"

    static func configuration(
        resource: URL? = resource,
        scopes: [String]? = ["mcp"],
        fallsBack: Bool = false,
        tokenValidator: (@Sendable (String?) async -> Bool)? = nil
    ) -> OAuthConfiguration {
        OAuthConfiguration(
            issuer: issuer,
            authorizationEndpoint: issuer.appendingPathComponent("authorize"),
            tokenEndpoint: issuer.appendingPathComponent("token"),
            jwksEndpoint: jwksURL,
            resource: resource,
            scopesSupported: scopes,
            fallsBackToAuthorizationHandler: fallsBack,
            tokenValidator: tokenValidator
        )
    }

    static func request(
        _ method: HTTPRequest.Method,
        _ path: String,
        token: String? = nil,
        host: String = "mcp.example.test",
        body: String? = nil
    ) -> HTTPRouteRequest<Data?> {
        var fields = HTTPFields()
        fields[.accept] = "application/json, text/event-stream"
        fields[.contentType] = "application/json"
        if let name = HTTPField.Name("Host") { fields[name] = host }
        if let token { fields[.authorization] = "Bearer \(token)" }
        return HTTPRouteRequest(
            method: method, uri: path, path: path, headerFields: fields, body: body.map { Data($0.utf8) },
            pathParams: [:], queryParams: [])
    }

    static let initialize = """
        {"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18",\
        "capabilities":{},"clientInfo":{"name":"test","version":"1"}}}
        """

    /// An RSA key whose public half is seeded into a cache under ``jwksURL``.
    struct Signer {
        let privateKey: _RSA.Signing.PrivateKey
        let keySet: JSONWebKeySet

        init() throws {
            privateKey = try _RSA.Signing.PrivateKey(keySize: .bits2048)
            let primitives = try privateKey.publicKey.getKeyPrimitives()
            keySet = JSONWebKeySet(keys: [JSONWebKey(
                kty: "RSA", kid: OAuthResourceServerTests.kid, use: "sig", alg: "RS256",
                n: primitives.modulus.base64URLEncodedString(),
                e: primitives.publicExponent.base64URLEncodedString()
            )])
        }

        func token(
            issuer: String = OAuthResourceServerTests.issuer.absoluteString,
            audience: String = OAuthResourceServerTests.resource.absoluteString,
            expires: Date = Date().addingTimeInterval(3600),
            kid: String = OAuthResourceServerTests.kid
        ) throws -> String {
            let header = #"{"alg":"RS256","typ":"at+jwt","kid":"\#(kid)"}"#
            let now = Int(Date().timeIntervalSince1970)
            let claims = """
                {"iss":"\(issuer)","sub":"owner","aud":"\(audience)","client_id":"test-client",\
                "scope":"mcp","iat":\(now),"nbf":\(now),"exp":\(Int(expires.timeIntervalSince1970))}
                """
            let signingInput = Data(header.utf8).base64URLEncodedString()
                + "." + Data(claims.utf8).base64URLEncodedString()
            let signature = try privateKey.signature(for: Data(signingInput.utf8), padding: .insecurePKCS1v1_5)
            return signingInput + "." + signature.rawRepresentation.base64URLEncodedString()
        }
    }

    // MARK: - Metadata

    @Test("Protected resource metadata names the issuer as its authorization server")
    func metadataNamesAuthorizationServer() async throws {
        let transport = HTTPSSETransport(server: Calculator(), port: 0)
        transport.oauthConfiguration = Self.configuration()

        let response = try await transport.handleOAuthProtectedResource(
            request: Self.request(.get, "/.well-known/oauth-protected-resource/mcp"))
        let metadata = try JSONSerialization.jsonObject(with: try #require(response.body)) as? [String: Any]

        #expect(response.status == .ok)
        #expect(metadata?["resource"] as? String == "https://mcp.example.test/mcp")
        #expect(metadata?["authorization_servers"] as? [String] == ["https://issuer.example.test"])
        #expect(metadata?["scopes_supported"] as? [String] == ["mcp"])
        #expect(metadata?["bearer_methods_supported"] as? [String] == ["header"])
        #expect(metadata?["jwks_uri"] as? String == Self.jwksURL.absoluteString)
    }

    @Test("Without a resource the metadata names the request's base URL and the OpenID scopes")
    func metadataDefaultsToBaseURL() async throws {
        let transport = HTTPSSETransport(server: Calculator(), port: 0)
        transport.oauthConfiguration = Self.configuration(resource: nil, scopes: nil)

        let response = try await transport.handleOAuthProtectedResource(
            request: Self.request(.get, "/.well-known/oauth-protected-resource", host: "localhost:8080"))
        let metadata = try JSONSerialization.jsonObject(with: try #require(response.body)) as? [String: Any]

        #expect(metadata?["resource"] as? String == "http://localhost:8080")
        #expect(metadata?["authorization_servers"] as? [String] == ["https://issuer.example.test"])
        #expect(metadata?["scopes_supported"] as? [String] == ["openid", "profile", "email"])
    }

    @Test("The metadata is also served under the resource's path (RFC 9728 §3.1)")
    func pathSpecificMetadataRoute() {
        let transport = HTTPSSETransport(server: Calculator(), port: 0)
        transport.oauthConfiguration = Self.configuration()
        let router = transport.buildRouter()

        #expect(router.match(method: .get, path: "/.well-known/oauth-protected-resource") != nil)
        #expect(router.match(method: .get, path: "/.well-known/oauth-protected-resource/mcp") != nil)
    }

    // MARK: - Challenge

    @Test("A request without a token gets the bearer challenge naming the metadata")
    func challengeWithoutToken() async throws {
        let transport = HTTPSSETransport(server: Calculator(), port: 0)
        transport.oauthConfiguration = Self.configuration(tokenValidator: { _ in false })

        let response = try await transport.handleStreamableHTTP(
            request: Self.request(.post, "/mcp", body: Self.initialize))

        #expect(response.status == .unauthorized)
        let metadataURL = "https://mcp.example.test/.well-known/oauth-protected-resource/mcp"
        #expect(response.headerFields[.wwwAuthenticate] == #"Bearer resource_metadata="\#(metadataURL)", scope="mcp""#)
        #expect(response.headerFields[.accessControlExposeHeaders]?.contains("WWW-Authenticate") == true)
    }

    @Test("A rejected token gets error=invalid_token")
    func challengeForRejectedToken() async throws {
        let transport = HTTPSSETransport(server: Calculator(), port: 0)
        transport.oauthConfiguration = Self.configuration(tokenValidator: { _ in false })

        let response = try await transport.handleStreamableHTTP(
            request: Self.request(.post, "/mcp", token: "forged", body: Self.initialize))

        #expect(response.status == .unauthorized)
        #expect(response.headerFields[.wwwAuthenticate]?.hasSuffix(#", error="invalid_token""#) == true)
    }

    @Test("Without a configured resource the challenge points at the request's base URL")
    func challengeWithoutResource() async throws {
        let transport = HTTPSSETransport(server: Calculator(), port: 0)
        transport.oauthConfiguration = Self.configuration(resource: nil, scopes: nil, tokenValidator: { _ in false })

        let response = try await transport.handleStreamableHTTP(
            request: Self.request(.post, "/mcp", host: "localhost:8080", body: Self.initialize))

        let metadataURL = "http://localhost:8080/.well-known/oauth-protected-resource"
        #expect(response.headerFields[.wwwAuthenticate] == #"Bearer resource_metadata="\#(metadataURL)""#)
    }

    @Test("Without OAuth a refused request carries no bearer challenge")
    func noChallengeWithoutOAuth() async throws {
        let transport = HTTPSSETransport(server: Calculator(), port: 0)
        transport.authorizationHandler = { _ in .unauthorized("no") }

        let response = try await transport.handleStreamableHTTP(
            request: Self.request(.post, "/mcp", token: "anything", body: Self.initialize))

        #expect(response.status == .unauthorized)
        #expect(response.headerFields[.wwwAuthenticate] == nil)
    }

    @Test("A challenge provider chooses the challenge per request, without OAuth configuration")
    func challengeProviderWithoutOAuth() async throws {
        let transport = HTTPSSETransport(server: Calculator(), port: 0)
        transport.authorizationHandler = { _ in .unauthorized("no") }
        transport.bearerChallengeProvider = { request, tokenPresented in
            guard request.header("Host") == "mcp.example.test" else { return nil }
            return tokenPresented ? #"Bearer error="invalid_token""# : "Bearer"
        }

        let publicResponse = try await transport.handleStreamableHTTP(
            request: Self.request(.post, "/mcp", body: Self.initialize))
        #expect(publicResponse.status == .unauthorized)
        #expect(publicResponse.headerFields[.wwwAuthenticate] == "Bearer")
        #expect(publicResponse.headerFields[.accessControlExposeHeaders]?.contains("WWW-Authenticate") == true)

        let rejected = try await transport.handleStreamableHTTP(
            request: Self.request(.post, "/mcp", token: "forged", body: Self.initialize))
        #expect(rejected.headerFields[.wwwAuthenticate] == #"Bearer error="invalid_token""#)

        let local = try await transport.handleStreamableHTTP(
            request: Self.request(.post, "/mcp", host: "127.0.0.1:8080", body: Self.initialize))
        #expect(local.status == .unauthorized)
        #expect(local.headerFields[.wwwAuthenticate] == nil)
        #expect(transport.buildRouter().match(method: .get, path: "/authorize") == nil)
    }

    @Test("A challenge provider replaces the OAuth-derived challenge, and nil sends none")
    func challengeProviderOverridesOAuth() async throws {
        let transport = HTTPSSETransport(server: Calculator(), port: 0)
        transport.oauthConfiguration = Self.configuration(tokenValidator: { _ in false })
        transport.bearerChallengeProvider = { _, _ in nil }

        let response = try await transport.handleStreamableHTTP(
            request: Self.request(.post, "/mcp", body: Self.initialize))

        #expect(response.status == .unauthorized)
        #expect(response.headerFields[.wwwAuthenticate] == nil)
    }

    // MARK: - Token validation

    @Test("Without validator or introspection, JWTs are checked against jwks_uri for the resource")
    func defaultJWTValidation() async throws {
        let signer = try Signer()
        let configuration = Self.configuration()
        let validator = try #require(configuration.jwtValidator)
        await validator.jwksCache.seed(signer.keySet, for: Self.jwksURL)

        #expect(configuration.expectedAudience == Self.resource.absoluteString)
        #expect(await configuration.validate(token: try signer.token()))
        let otherResource = try signer.token(audience: "https://other.example.test/mcp")
        #expect(await configuration.validate(token: otherResource) == false, "a token for another resource is refused")
        let otherIssuer = try signer.token(issuer: "https://evil.example.test")
        #expect(await configuration.validate(token: otherIssuer) == false)
        let expired = try signer.token(expires: Date().addingTimeInterval(-600))
        #expect(await configuration.validate(token: expired) == false)
        let otherKey = try Signer().token()
        #expect(await configuration.validate(token: otherKey) == false, "a token signed by another key is refused")
    }

    @Test("Without an audience or resource, default JWT validation denies every token")
    func defaultJWTValidationNeedsAudience() async throws {
        let configuration = Self.configuration(resource: nil)

        #expect(configuration.expectedAudience == nil)
        #expect(configuration.jwtValidator == nil)
        #expect(await configuration.validate(token: try Signer().token()) == false)
    }

    @Test("A forced key refresh keeps a set fetched or attempted within the last minute")
    func forcedRefreshIsRateLimited() async throws {
        let cache = JWKSCache()
        let url = URL(string: "https://keys.invalid/jwks.json")!
        let keySet = try Signer().keySet

        await cache.seed(keySet, for: url)
        let cached = try await cache.getJWKS(at: url, forceRefresh: true)
        #expect(cached.keys.map(\.kid) == keySet.keys.map(\.kid))

        await cache.seed(keySet, for: url, at: Date().addingTimeInterval(-120))
        #expect(try await cache.getJWKS(at: url) .keys.count == 1, "a valid entry is used without a refresh")
        await #expect(throws: (any Error).self, "an older entry is refetched when forced") {
            _ = try await cache.getJWKS(at: url, forceRefresh: true)
        }
        let afterFailure = try await cache.getJWKS(at: url, forceRefresh: true)
        #expect(afterFailure.keys.map(\.kid) == keySet.keys.map(\.kid), "a failed refresh also waits a minute")
    }

    @Test("The JSON configuration reads resource and scopes, and binds the audience to the resource")
    func jsonConfiguration() throws {
        let json = """
            {"issuer":"https://issuer.example.test","authorization_endpoint":"https://issuer.example.test/authorize",
             "token_endpoint":"https://issuer.example.test/token",
             "jwks_uri":"https://issuer.example.test/keys/jwks.json",
             "resource":"https://mcp.example.test/mcp","scopes_supported":["mcp"]}
            """
        let configuration = try JSONDecoder().decode(JSONOAuthConfiguration.self, from: Data(json.utf8))
            .toOAuthConfiguration()

        #expect(configuration.resource == Self.resource)
        #expect(configuration.scopesSupported == ["mcp"])
        #expect(configuration.expectedAudience == Self.resource.absoluteString)
        #expect(configuration.jwksEndpoint == Self.jwksURL)
        #expect(configuration.jwtValidator != nil)
    }

    @Test("A JSON configuration without audience or resource denies every token")
    func jsonConfigurationNeedsAudience() async throws {
        let json = """
            {"issuer":"https://issuer.example.test","authorization_endpoint":"https://issuer.example.test/authorize",
             "token_endpoint":"https://issuer.example.test/token",
             "jwks_uri":"https://issuer.example.test/keys/jwks.json"}
            """
        let configuration = try JSONDecoder().decode(JSONOAuthConfiguration.self, from: Data(json.utf8))
            .toOAuthConfiguration()

        #expect(configuration.jwtValidator == nil)
        #expect(await configuration.validate(token: try Signer().token()) == false)
    }

    // MARK: - Sessions and own credentials

    @Test("A session keeps a JWT until its exp, an opaque token for 24 hours")
    func sessionTokenExpiry() throws {
        let transport = HTTPSSETransport(server: Calculator(), port: 0)
        let expiry = Date(timeIntervalSince1970: Double(Int(Date().timeIntervalSince1970) + 600))
        let now = Date()

        #expect(transport.sessionTokenExpiry(for: try Signer().token(expires: expiry), now: now) == expiry)
        let dayLater = now.addingTimeInterval(24 * 60 * 60)
        #expect(transport.sessionTokenExpiry(for: "opaque-key", now: now) == dayLater)
    }

    @Test("The server's own credentials work next to OAuth only when asked to")
    func fallsBackToAuthorizationHandler() async {
        let transport = HTTPSSETransport(server: Calculator(), port: 0)
        transport.authorizationHandler = { token in token == "peer-key" ? .authorized : .unauthorized("unknown") }

        transport.oauthConfiguration = Self.configuration(tokenValidator: { _ in false })
        #expect(await transport.validateNewToken("peer-key") == false)

        transport.oauthConfiguration = Self.configuration(fallsBack: true, tokenValidator: { _ in false })
        #expect(await transport.validateNewToken("peer-key"))
        #expect(await transport.validateNewToken("stranger") == false)
        guard case .unauthorized = await transport.authorize(nil, sessionID: nil) else {
            Issue.record("a request without a token must still be refused")
            return
        }
    }
}
#endif
