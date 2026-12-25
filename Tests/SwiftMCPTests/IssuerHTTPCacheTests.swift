#if Server
import SwiftCross
import HTTPTypes
import Testing
@testable import SwiftMCP

@Suite("Issuer HTTP cache freshness", .tags(.unit), .loopbackShared, .timeLimit(.minutes(1)))
struct IssuerHTTPCacheTests {
    private actor Document {
        var body: Data
        var requests = 0

        init(_ body: Data) { self.body = body }

        func replace(with body: Data) { self.body = body }

        func response() -> HTTPRouteResponse<Data?> {
            requests += 1
            return HTTPRouteResponse(
                status: .ok,
                headerFields: [.contentType: "application/json", .cacheControl: "max-age=3600"],
                body: body)
        }
    }

    private func expectFreshDocument(
        path: String = "/\(UUID().uuidString)/.well-known/openid-configuration",
        first: String,
        second: String,
        fetch: (URL) async throws -> String
    ) async throws {
        let document = Document(Data(first.utf8))
        let server = HTTPSSETransport(host: "127.0.0.1", port: 0)
        server.addRoute(.get, path, handler: { _ in await document.response() })
        try await server.start()
        do {
            let url = URL(string: "http://127.0.0.1:\(server.port)\(path)")!
            let request = URLRequest(url: url)
            defer { URLCache.shared.removeCachedResponse(for: request) }
            #expect(try await fetch(url) == "old")

            // Seed explicitly: whether and when a session stores the first response is up to URLSession.
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [
                "Content-Type": "application/json", "Cache-Control": "max-age=3600"
            ])!
            URLCache.shared.storeCachedResponse(
                CachedURLResponse(response: response, data: Data(first.utf8)), for: request)
            await document.replace(with: Data(second.utf8))

            #expect(try await fetch(url) == "new")
            #expect(await document.requests == 2)
            try await server.stop()
        } catch {
            try? await server.stop()
            throw error
        }
    }

    @Test("The metadata mirror fetches changed registration endpoints despite a cacheable response")
    func mirroredMetadata() async throws {
        try await expectFreshDocument(
            path: "/.well-known/oauth-authorization-server/\(UUID().uuidString)",
            first: #"{"registration_endpoint":"https://issuer.example/old"}"#,
            second: #"{"registration_endpoint":"https://issuer.example/new"}"#
        ) { url in
            let issuer = url.deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().appendingPathComponent(url.lastPathComponent)
            let mirror = HTTPSSETransport(server: Calculator(), port: 0)
            mirror.oauthConfiguration = OAuthModeTests.external(issuer: issuer, mirror: true)
            let response = try await mirror.handleMirroredAuthorizationServerMetadata(
                request: OAuthModeTests.request(.get, "/.well-known/oauth-authorization-server"))
            #expect(response.status == .ok)
            let metadata = try #require(try OAuthModeTests.json(response.body))
            let endpoint = try #require(metadata["registration_endpoint"] as? String)
            return try #require(URL(string: endpoint)).lastPathComponent
        }
    }

    @Test("Forwarded JWKS requests see rotated keys despite a cacheable response")
    func forwardedRotatedKeys() async throws {
        let proxy = HTTPSSETransport(server: Calculator(), port: 0)
        try await expectFreshDocument(
            path: "/\(UUID().uuidString)/.well-known/jwks.json",
            first: #"{"keys":[{"kty":"RSA","kid":"old"}]}"#,
            second: #"{"keys":[{"kty":"RSA","kid":"new"}]}"#
        ) { url in
            let issuer = url.deletingLastPathComponent().deletingLastPathComponent()
            proxy.oauthConfiguration = OAuthConfiguration(
                issuer: issuer,
                authorizationEndpoint: issuer.appendingPathComponent("authorize"),
                tokenEndpoint: issuer.appendingPathComponent("token"),
                jwksEndpoint: url)
            let response = try await proxy.handleOAuthProxy(
                request: OAuthModeTests.request(.get, "/.well-known/jwks.json"))
            #expect(response.status == .ok)
            let jwks = try JSONDecoder().decode(JSONWebKeySet.self, from: #require(response.body))
            return try #require(jwks.keys.first).kid
        }
    }

    @Test("A cacheable JWKS is fetched again after key rotation")
    func rotatedKeys() async throws {
        try await expectFreshDocument(
            first: #"{"keys":[{"kty":"RSA","kid":"old"}]}"#,
            second: #"{"keys":[{"kty":"RSA","kid":"new"}]}"#
        ) { url in
            let jwks = try await JSONWebKeySet(fromURL: url)
            return try #require(jwks.keys.first).kid
        }
    }

    @Test("OIDC discovery sees changed endpoints despite a cacheable response")
    func changedMetadata() async throws {
        func metadata(_ version: String) -> String {
            """
            {"issuer":"https://issuer.example","authorization_endpoint":"https://issuer.example/authorize",
             "token_endpoint":"https://issuer.example/token","jwks_uri":"https://issuer.example/\(version)"}
            """
        }
        try await expectFreshDocument(first: metadata("old"), second: metadata("new")) { url in
            let issuer = url.deletingLastPathComponent().deletingLastPathComponent()
            let configuration = await OAuthConfiguration(issuer: issuer)
            return try #require(configuration?.jwksEndpoint).lastPathComponent
        }
    }
}
#endif
