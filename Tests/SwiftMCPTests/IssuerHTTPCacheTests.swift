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
        first: String,
        second: String,
        fetch: (URL) async throws -> String
    ) async throws {
        let document = Document(Data(first.utf8))
        let server = HTTPSSETransport(host: "127.0.0.1", port: 0)
        let path = "/\(UUID().uuidString)/.well-known/openid-configuration"
        server.addRoute(.get, path, handler: { _ in await document.response() })
        try await server.start()
        do {
            let url = URL(string: "http://127.0.0.1:\(server.port)\(path)")!
            let request = URLRequest(url: url)
            defer { URLCache.shared.removeCachedResponse(for: request) }
            #expect(try await fetch(url) == "old")

            // Seed explicitly so the test does not race URLSession storing the first response.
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

    @Test("Proxy userinfo fetches the identity belonging to each token")
    func differentUsers() async throws {
        let server = HTTPSSETransport(host: "127.0.0.1", port: 0)
        let path = "/\(UUID().uuidString)/userinfo"
        let recorder = OAuthUserInfoTests.Recorder()
        server.addRoute(.get, path, handler: { request in
            let authorization = request.headerFields[.authorization]
            await recorder.record(authorization)
            let subject = authorization == "Bearer first-token" ? "first-user" : "second-user"
            return HTTPRouteResponse<Data?>(
                status: .ok,
                headerFields: [.contentType: "application/json", .cacheControl: "max-age=3600"],
                body: Data(#"{"sub":"\#(subject)"}"#.utf8))
        })
        try await server.start()
        do {
            let url = URL(string: "http://127.0.0.1:\(server.port)\(path)")!
            defer { URLCache.shared.removeCachedResponse(for: URLRequest(url: url)) }
            let issuer = url.deletingLastPathComponent()
            let configuration = OAuthConfiguration(
                issuer: issuer,
                authorizationEndpoint: issuer.appendingPathComponent("authorize"),
                tokenEndpoint: issuer.appendingPathComponent("token"),
                mode: .proxy)
            let first = await configuration.fetchUserInfo(token: "first-token")
            let second = await configuration.fetchUserInfo(token: "second-token")
            #expect(first?.sub == "first-user")
            #expect(second?.sub == "second-user")
            #expect(await recorder.userInfoTokens == ["Bearer first-token", "Bearer second-token"])
            try await server.stop()
        } catch {
            try? await server.stop()
            throw error
        }
    }
}
#endif
