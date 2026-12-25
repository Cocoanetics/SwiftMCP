//
//  OAuthModeTests.swift
//  SwiftMCP
//
//  OAuthConfiguration.Mode: `.proxy` keeps the routes and responses of earlier versions,
//  `.externalAuthorizationServer` is a pure protected resource that forwards nothing,
//  optionally mirroring the issuer's authorization server metadata.
//

#if Server
import Foundation
import HTTPTypes
import Testing
@testable import SwiftMCP

@Suite("OAuth configuration modes", .tags(.unit))
struct OAuthModeTests {
    /// Every route the proxy mode has always registered, as `METHOD pattern`.
    static let proxyRoutes = [
        "GET /.well-known/oauth-authorization-server",
        "GET /.well-known/oauth-protected-resource",
        "GET /.well-known/oauth-protected-resource/*",
        "GET /.well-known/openid-configuration",
        "* /authorize",
        "* /oauth/*",
        "* /userinfo",
        "* /.well-known/jwks.json",
        "* /u/*"
    ]

    static func routes(of transport: HTTPSSETransport) -> [String] {
        transport.oauthRoutes().map { "\($0.method?.rawValue ?? "*") \($0.pathPattern)" }
    }

    /// The demo's `oauth-config-example.json`, as committed at the repository root.
    static let exampleJSON = """
        {
          "issuer": "https://auth.example.com",
          "authorization_endpoint": "https://auth.example.com/oauth/authorize",
          "token_endpoint": "https://auth.example.com/oauth/token",
          "jwks_uri": "https://auth.example.com/.well-known/jwks.json",
          "resource": "https://mcp.example.com/mcp",
          "scopes_supported": ["mcp"]
        }
        """

    /// The demo's example configuration. Read from the repository when its sources are
    /// at hand, which must still match ``exampleJSON``; else, as on a device, that copy.
    static func exampleConfiguration() throws -> OAuthConfiguration {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let embedded = try JSONDecoder().decode(JSONOAuthConfiguration.self, from: Data(exampleJSON.utf8))
        if let file = try? Data(contentsOf: root.appendingPathComponent("oauth-config-example.json")) {
            #expect(try json(file) == json(exampleJSON), "oauth-config-example.json changed")
        }
        return try embedded.toOAuthConfiguration()
    }

    static func external(issuer: URL, mirror: Bool = false) -> OAuthConfiguration {
        OAuthConfiguration(
            issuer: issuer,
            authorizationEndpoint: issuer.appendingPathComponent("authorize"),
            tokenEndpoint: issuer.appendingPathComponent("token"),
            resource: URL(string: "https://mcp.example.test/mcp")!,
            scopesSupported: ["mcp"],
            mode: .externalAuthorizationServer,
            mirrorsAuthorizationServerMetadata: mirror,
            tokenValidator: { _ in false }
        )
    }

    /// A JSON document as a comparable dictionary.
    static func json(_ body: Data?) throws -> NSDictionary? {
        try JSONSerialization.jsonObject(with: try #require(body)) as? NSDictionary
    }

    static func json(_ text: String) throws -> NSDictionary? {
        try json(Data(text.utf8))
    }

    static func request(_ method: HTTPRequest.Method, _ path: String, body: String? = nil) -> HTTPRouteRequest<Data?> {
        OAuthResourceServerTests.request(method, path, body: body)
    }

    // MARK: - Proxy

    @Test("The example JSON configuration keeps the proxy routes and metadata responses")
    func exampleConfigurationIsUnchanged() async throws {
        let configuration = try Self.exampleConfiguration()
        #expect(configuration.mode == .proxy)
        #expect(configuration.transparentProxy == false)

        let transport = HTTPSSETransport(server: Calculator(), port: 0)
        transport.oauthConfiguration = configuration
        #expect(Self.routes(of: transport) == Self.proxyRoutes)

        let authorizationServer = try await transport.handleOAuthAuthorizationServer(
            request: Self.request(.get, "/.well-known/oauth-authorization-server"))
        #expect(try Self.json(authorizationServer.body) == Self.json("""
            {
              "authorization_endpoint" : "https://auth.example.com/oauth/authorize",
              "code_challenge_methods_supported" : [
                "S256"
              ],
              "grant_types_supported" : [
                "authorization_code",
                "client_credentials",
                "refresh_token"
              ],
              "issuer" : "https://auth.example.com",
              "jwks_uri" : "https://auth.example.com/.well-known/jwks.json",
              "response_types_supported" : [
                "code",
                "token"
              ],
              "scopes_supported" : [
                "mcp"
              ],
              "token_endpoint" : "https://auth.example.com/oauth/token"
            }
            """))

        let protectedResource = try await transport.handleOAuthProtectedResource(
            request: Self.request(.get, "/.well-known/oauth-protected-resource/mcp"))
        #expect(try Self.json(protectedResource.body) == Self.json("""
            {
              "authorization_servers" : [
                "https://auth.example.com"
              ],
              "bearer_methods_supported" : [
                "header"
              ],
              "issuer" : "https://auth.example.com",
              "jwks_uri" : "https://auth.example.com/.well-known/jwks.json",
              "resource" : "https://mcp.example.com/mcp",
              "scopes_supported" : [
                "mcp"
              ],
              "token_endpoint" : "https://auth.example.com/oauth/token"
            }
            """))
    }

    @Test("Transparent proxy configurations keep every proxy route")
    func transparentProxyRoutes() {
        let transport = HTTPSSETransport(server: Calculator(), port: 0)
        transport.oauthConfiguration = OAuthConfiguration(
            issuer: URL(string: "https://tenant.auth0.example")!,
            authorizationEndpoint: URL(string: "https://tenant.auth0.example/authorize")!,
            tokenEndpoint: URL(string: "https://tenant.auth0.example/oauth/token")!,
            transparentProxy: true)

        #expect(Self.routes(of: transport) == Self.proxyRoutes)
        #expect(transport.oauthConfiguration?.transparentProxy == true)
    }

    // MARK: - External authorization server

    @Test("An external authorization server gets only the protected resource metadata routes")
    func externalRoutes() {
        let transport = HTTPSSETransport(server: Calculator(), port: 0)
        transport.oauthConfiguration = Self.external(issuer: URL(string: "https://as.example.test")!)
        let router = transport.buildRouter()

        #expect(Self.routes(of: transport) == [
            "GET /.well-known/oauth-protected-resource",
            "GET /.well-known/oauth-protected-resource/*"
        ])
        for path in ["/authorize", "/oauth/register", "/oauth/token", "/userinfo", "/u/login",
                     "/.well-known/jwks.json", "/.well-known/openid-configuration",
                     "/.well-known/oauth-authorization-server"] {
            #expect(router.match(method: .get, path: path) == nil, "\(path)")
        }
    }

    @Test("An external authorization server is named by the metadata and the challenge")
    func externalMetadataAndChallenge() async throws {
        let transport = HTTPSSETransport(server: Calculator(), port: 0)
        transport.oauthConfiguration = Self.external(issuer: URL(string: "https://as.example.test")!)

        let response = try await transport.handleOAuthProtectedResource(
            request: Self.request(.get, "/.well-known/oauth-protected-resource/mcp"))
        let metadata = try JSONSerialization.jsonObject(with: try #require(response.body)) as? [String: Any]
        #expect(metadata?["resource"] as? String == "https://mcp.example.test/mcp")
        #expect(metadata?["authorization_servers"] as? [String] == ["https://as.example.test"])

        let refused = try await transport.handleStreamableHTTP(
            request: Self.request(.post, "/mcp", body: OAuthResourceServerTests.initialize))
        #expect(refused.status == .unauthorized)
        let metadataURL = "https://mcp.example.test/.well-known/oauth-protected-resource/mcp"
        #expect(refused.headerFields[.wwwAuthenticate] == #"Bearer resource_metadata="\#(metadataURL)", scope="mcp""#)
    }

    @Test("An external authorization server never acts as a transparent proxy")
    func externalIgnoresTransparentProxy() {
        let configuration = OAuthConfiguration(
            issuer: URL(string: "https://as.example.test")!,
            authorizationEndpoint: URL(string: "https://as.example.test/authorize")!,
            tokenEndpoint: URL(string: "https://as.example.test/token")!,
            transparentProxy: true,
            mode: .externalAuthorizationServer)
        #expect(configuration.transparentProxy == false)
    }

    @Test("The bearer challenge provider and async handler work with an external authorization server")
    func externalKeepsServerHooks() async throws {
        let transport = HTTPSSETransport(server: Calculator(), port: 0)
        transport.oauthConfiguration = OAuthConfiguration(
            issuer: URL(string: "https://as.example.test")!,
            authorizationEndpoint: URL(string: "https://as.example.test/authorize")!,
            tokenEndpoint: URL(string: "https://as.example.test/token")!,
            fallsBackToAuthorizationHandler: true,
            mode: .externalAuthorizationServer,
            tokenValidator: { _ in false })
        transport.asyncAuthorizationHandler = { token in token == "peer-key" ? .authorized : .unauthorized("unknown") }
        transport.bearerChallengeProvider = { _, _ in #"Bearer realm="custom""# }

        #expect(await transport.validateNewToken("peer-key"))
        let refused = try await transport.handleStreamableHTTP(
            request: Self.request(.post, "/mcp", body: OAuthResourceServerTests.initialize))
        #expect(refused.status == .unauthorized)
        #expect(refused.headerFields[.wwwAuthenticate] == #"Bearer realm="custom""#)
    }

    @Test("External mode never sends local credentials to an implicit userinfo endpoint")
    func externalDoesNotFetchUserInfo() async throws {
        let issuer = HTTPSSETransport(host: "127.0.0.1", port: 0)
        issuer.addRoute(.get, "/userinfo", handler: { _ in
            HTTPRouteResponse<Data?>(status: .ok, headerFields: [.contentType: "application/json"],
                                     body: Data(#"{"sub":"unexpected-userinfo-request"}"#.utf8))
        })
        try await issuer.start()
        do {
            let configuration = Self.external(issuer: URL(string: "http://127.0.0.1:\(issuer.port)")!)
            #expect(await configuration.fetchUserInfo(token: "local-test-credential") == nil)
            try await issuer.stop()
        } catch {
            try? await issuer.stop()
            throw error
        }
    }

    @Test("The JSON configuration reads the mode, the mirror and the token checks")
    func jsonConfiguration() throws {
        let json = """
            {"issuer":"https://as.example.test","authorization_endpoint":"https://as.example.test/authorize",
             "token_endpoint":"https://as.example.test/token","resource":"https://mcp.example.test/mcp",
             "mode":"external_authorization_server","mirror_authorization_server_metadata":true,
             "expected_token_type":"at+jwt","required_scopes":["mcp"]}
            """
        let configuration = try JSONDecoder().decode(JSONOAuthConfiguration.self, from: Data(json.utf8))
            .toOAuthConfiguration()

        #expect(configuration.mode == .externalAuthorizationServer)
        #expect(configuration.mirrorsAuthorizationServerMetadata)
        let options = try #require(configuration.jwtValidator?.options)
        #expect(options.expectedType == "at+jwt")
        #expect(options.requiredScopes == ["mcp"])
    }

    @Test("The issuer's metadata URL inserts the well-known path before the issuer's path (RFC 8414 §3.1)")
    func authorizationServerMetadataURL() {
        let plain = Self.external(issuer: URL(string: "https://as.example.test")!)
        #expect(plain.authorizationServerMetadataURL?.absoluteString
            == "https://as.example.test/.well-known/oauth-authorization-server")
        let tenant = Self.external(issuer: URL(string: "https://as.example.test/tenant/")!)
        #expect(tenant.authorizationServerMetadataURL?.absoluteString
            == "https://as.example.test/.well-known/oauth-authorization-server/tenant")
    }

    @Test("The mirror serves the issuer's own metadata document, or 502 without one", .timeLimit(.minutes(1)))
    func mirrorsIssuerMetadata() async throws {
        let document = #"{"issuer":"http://127.0.0.1","registration_endpoint":"http://127.0.0.1/register"}"#
        let issuer = HTTPSSETransport(host: "127.0.0.1", port: 0)
        issuer.addRoute(.get, "/.well-known/oauth-authorization-server", handler: { _ in
            HTTPRouteResponse<Data?>(status: .ok, headerFields: [.contentType: "application/json"],
                                     body: Data(document.utf8))
        })
        try await issuer.start()
        do {
            let transport = HTTPSSETransport(server: Calculator(), port: 0)
            transport.oauthConfiguration = Self.external(
                issuer: URL(string: "http://127.0.0.1:\(issuer.port)")!, mirror: true)
            #expect(Self.routes(of: transport).contains("GET /.well-known/oauth-authorization-server"))
            #expect(transport.buildRouter().match(method: .get, path: "/oauth/register") == nil)

            let mirrored = try await transport.handleMirroredAuthorizationServerMetadata(
                request: Self.request(.get, "/.well-known/oauth-authorization-server"))
            #expect(mirrored.status == .ok)
            #expect(mirrored.headerFields[.contentType] == "application/json")
            #expect(mirrored.body == Data(document.utf8))

            transport.oauthConfiguration = Self.external(
                issuer: URL(string: "http://127.0.0.1:\(issuer.port)/missing")!, mirror: true)
            let missing = try await transport.handleMirroredAuthorizationServerMetadata(
                request: Self.request(.get, "/.well-known/oauth-authorization-server"))
            #expect(missing.status == .badGateway)
            try await issuer.stop()
        } catch {
            try? await issuer.stop()
            throw error
        }
    }
}

extension OAuthModeTests {
    @Test("An external authorization server's keys check tokens, but are not the metadata's jwks_uri",
          arguments: [nil, URL(string: "https://as.example.test/keys")])
    func externalMetadataHasNoKeySet(jwksEndpoint: URL?) async throws {
        let configuration = OAuthConfiguration(
            issuer: URL(string: "https://as.example.test")!,
            authorizationEndpoint: URL(string: "https://as.example.test/authorize")!,
            tokenEndpoint: URL(string: "https://as.example.test/token")!,
            jwksEndpoint: jwksEndpoint,
            resource: URL(string: "https://mcp.example.test/mcp")!,
            mode: .externalAuthorizationServer)
        let transport = HTTPSSETransport(server: Calculator(), port: 0)
        transport.oauthConfiguration = configuration

        let response = try await transport.handleOAuthProtectedResource(
            request: Self.request(.get, "/.well-known/oauth-protected-resource/mcp"))
        let document = try JSONSerialization.jsonObject(with: try #require(response.body))
        let metadata = try #require(document as? [String: Any])
        #expect(metadata["jwks_uri"] == nil)

        let validator = try #require(configuration.jwtValidator)
        #expect(validator.jwksURL == jwksEndpoint)
    }
}
#endif
