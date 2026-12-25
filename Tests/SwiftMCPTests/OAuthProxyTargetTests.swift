//
//  OAuthProxyTargetTests.swift
//  SwiftMCP
//
//  Where the OAuth proxy sends a request: its path goes behind the issuer, and its query
//  gets there as the client sent it.
//

#if Server
import Foundation
import HTTPTypes
import Testing
@testable import SwiftMCP

@Suite("Targets of the OAuth proxy", .tags(.unit), .loopbackShared, .timeLimit(.minutes(1)))
struct OAuthProxyTargetTests {
    private static let issuer = "https://issuer.example.test"

    /// Sends a request for `target` to a proxy for `issuer`.
    private static func get(
        _ target: String, issuer: String = issuer, audience: String? = nil
    ) async throws -> InMemoryHTTPServerAdapter.Exchange {
        let url = try #require(URL(string: issuer))
        let proxy = HTTPSSETransport(server: Calculator(), host: "127.0.0.1")
        proxy.oauthConfiguration = OAuthConfiguration(
            issuer: url,
            authorizationEndpoint: url.appendingPathComponent("authorize"),
            tokenEndpoint: url.appendingPathComponent("oauth/token"),
            audience: audience,
            transparentProxy: true,
            tokenValidator: { _ in true })
        return await InMemoryHTTPServerAdapter(engine: proxy).send(method: .get, path: target)
    }

    /// Where the proxy redirects a client that asks for `target`.
    private static func redirect(
        of target: String, issuer: String = issuer, audience: String? = nil
    ) async throws -> String? {
        let exchange = try await get(target, issuer: issuer, audience: audience)
        #expect(exchange.status == .found)
        return exchange.headerFields[.location]
    }

    /// What a local issuer gets when a client asks the proxy for each of `targets`. All its
    /// endpoints are below `path`.
    private static func forwarded(_ targets: [String], issuerPath path: String = "") async throws -> [String] {
        let received = HTTPTransportBox<[String]>([])
        let issuer = HTTPSSETransport(host: "127.0.0.1", port: 0)
        issuer.addRoute(.get, "/*", handler: { request in
            received.modify { $0.append(request.uri) }
            return HTTPRouteResponse<Data?>.text("from the issuer")
        })
        try await issuer.start()
        do {
            for target in targets {
                let exchange = try await get(target, issuer: "http://127.0.0.1:\(issuer.port)\(path)")
                #expect(exchange.status == .ok, "\(target)")
            }
            try await issuer.stop()
        } catch {
            try? await issuer.stop()
            throw error
        }
        return received.value
    }

    @Test("The redirect to a login page keeps the query, one slash behind the issuer", arguments: [
        "https://issuer.example.test", "https://issuer.example.test/tenant"
    ], ["", "/"])
    func loginPage(issuer: String, end: String) async throws {
        #expect(try await Self.redirect(of: "/u/login?state=abc", issuer: issuer + end)
            == "\(issuer)/u/login?state=abc")
    }

    @Test("The issuer gets the path and the query of a forwarded request", arguments: ["", "/", "/tenant", "/tenant/"])
    func forwardedRequests(issuerPath: String) async throws {
        let targets = [
            "/oauth/resume?state=abc", "/oauth/resume?state=a%2Bb", "/oauth/token?state=a%2Bb", "/oauth/a%2Fb",
            "/userinfo?v=2", "/.well-known/jwks.json?v=2", "/.well-known/openid-configuration?v=2"
        ]
        let base = issuerPath.hasSuffix("/") ? String(issuerPath.dropLast()) : issuerPath
        #expect(try await Self.forwarded(targets, issuerPath: issuerPath) == targets.map { base + $0 })
    }

    @Test("Of the parameters of a sign-in only scope and audience get additions", arguments: [
        ("state=a%2Bb&scope=openid", "state=a%2Bb&scope=openid&audience=https%3A%2F%2Fapi.example.test%2Fa%2Bb"),
        ("scope=mcp%2Bread&audience=other&state=a%2Bb",
         "scope=mcp%2Bread%20openid%20profile%20email&audience=other&state=a%2Bb"),
        ("state=a%2Bb&audience=other&scope=", "state=a%2Bb&audience=other&scope=openid%20profile%20email"),
        ("audience=other&state=a+b%20c&redirect_uri=http%3A%2F%2F127.0.0.1%2F%3Fa%3Db%26c",
         "audience=other&state=a+b%20c&redirect_uri=http%3A%2F%2F127.0.0.1%2F%3Fa%3Db%26c"
            + "&scope=openid%20profile%20email")
    ])
    func signIn(query: String, expected: String) async throws {
        let location = try await Self.redirect(of: "/authorize?\(query)", audience: "https://api.example.test/a+b")
        #expect(location == "\(Self.issuer)/authorize?\(expected)")
    }

    @Test("What no URL can contain is encoded, and the rest of the query stays as it is", arguments: [
        ("/u/%zz?state=%zz", "/u/%25zz?state=%25zz"),
        ("/u/login?state=a%2Bb&next=http://[::1]/|%", "/u/login?state=a%2Bb&next=http://%5B::1%5D/%7C%25"),
        ("/u/\u{E9}t\u{E9}?state=a%2Bb", "/u/%C3%A9t%C3%A9?state=a%2Bb")
    ])
    func invalidTarget(target: String, expected: String) async throws {
        #expect(try await Self.redirect(of: target) == Self.issuer + expected)
        let forwarded = "/oauth" + target.dropFirst(2)
        #expect(try await Self.forwarded([forwarded, "/userinfo"])
            == ["/oauth" + expected.dropFirst(2), "/userinfo"])
    }
}
#endif
