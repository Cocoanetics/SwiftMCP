//
//  OAuthProxyURLTests.swift
//  SwiftMCP
//
//  Regression tests for OAuth proxy URL handling: preserving an endpoint's own query on
//  redirects and forwarded requests, keeping the issuer's port on relative Location headers,
//  and keeping query-bearing URLs out of trace logs.
//

#if Server
import Foundation
import HTTPTypes
import Testing
@testable import SwiftMCP

@Suite("OAuth proxy URL handling", .tags(.unit), .loopbackShared, .timeLimit(.minutes(1)))
struct OAuthProxyURLTests {
    /// Runs `body` with a local issuer bound to an ephemeral loopback port.
    private static func withIssuer(
        configure: (HTTPSSETransport) -> Void = { _ in },
        body: (_ issuer: HTTPSSETransport) async throws -> Void
    ) async throws {
        let issuer = HTTPSSETransport(host: "127.0.0.1", port: 0)
        configure(issuer)
        try await issuer.start()
        do {
            try await body(issuer)
            try await issuer.stop()
        } catch {
            try? await issuer.stop()
            throw error
        }
    }

    private static func makeProxy(configuration: OAuthConfiguration) -> InMemoryHTTPServerAdapter {
        let proxy = HTTPSSETransport(server: Calculator(), host: "127.0.0.1")
        proxy.oauthConfiguration = configuration
        return InMemoryHTTPServerAdapter(engine: proxy)
    }

    @Test("Authorization redirects keep the endpoint's own query and let it win name collisions")
    func authorizeRedirectKeepsEndpointQuery() async throws {
        try await Self.withIssuer { issuer in
            let base = "http://127.0.0.1:\(issuer.port)"
            let issuerURL = try #require(URL(string: base))
            let adapter = Self.makeProxy(configuration: OAuthConfiguration(
                issuer: issuerURL,
                authorizationEndpoint: try #require(URL(string: "\(base)/authorize?p=B2C_1_signin")),
                tokenEndpoint: issuerURL.appendingPathComponent("oauth/token"),
                audience: "https://api.example.test/a+b",
                transparentProxy: true,
                tokenValidator: { _ in true }))

            let withClientQuery = await adapter.send(method: .get, path: "/authorize?state=a%2Bb&scope=mcp%2Bread")
            #expect(withClientQuery.status == .found)
            #expect(withClientQuery.headerFields[.location]
                == "\(base)/authorize?p=B2C_1_signin&state=a%2Bb"
                    + "&scope=mcp%2Bread%20openid%20profile%20email"
                    + "&audience=https%3A%2F%2Fapi.example.test%2Fa%2Bb")

            let withCollision = await adapter.send(
                method: .get, path: "/authorize?p=attacker&state=a%2Bb&scope=openid&audience=other")
            #expect(withCollision.status == .found)
            #expect(withCollision.headerFields[.location]
                == "\(base)/authorize?p=B2C_1_signin&state=a%2Bb&scope=openid&audience=other")

            let withoutClientQuery = await adapter.send(method: .get, path: "/authorize")
            #expect(withoutClientQuery.status == .found)
            #expect(withoutClientQuery.headerFields[.location]
                == "\(base)/authorize?p=B2C_1_signin"
                    + "&audience=https%3A%2F%2Fapi.example.test%2Fa%2Bb"
                    + "&scope=openid%20profile%20email")

            let endpointOwnsAudienceAndScope = Self.makeProxy(configuration: OAuthConfiguration(
                issuer: issuerURL,
                authorizationEndpoint: try #require(
                    URL(string: "\(base)/authorize?p=policy&audience=endpoint-aud&scope=openid%20custom")),
                tokenEndpoint: issuerURL.appendingPathComponent("oauth/token"),
                audience: "https://api.example.test/a+b",
                transparentProxy: true,
                tokenValidator: { _ in true }))
            let endpointWinsAll = await endpointOwnsAudienceAndScope.send(
                method: .get, path: "/authorize?p=client&audience=client-aud&scope=client-scope&state=a%2Bb")
            #expect(endpointWinsAll.status == .found)
            #expect(endpointWinsAll.headerFields[.location]
                == "\(base)/authorize?p=policy&audience=endpoint-aud&scope=openid%20custom&state=a%2Bb")
        }
    }

    @Test("Forwarded metadata endpoints keep their own query, append client params, and win collisions")
    func forwardedEndpointsKeepOwnQuery() async throws {
        let received = HTTPTransportBox<[String]>([])
        try await Self.withIssuer(configure: { issuer in
            issuer.addRoute(.get, "/*", handler: { request in
                received.modify { $0.append(request.uri) }
                return HTTPRouteResponse<Data?>.text("ok")
            })
        }, body: { issuer in
            let base = "http://127.0.0.1:\(issuer.port)"
            let issuerURL = try #require(URL(string: base))
            let tokenEndpoint = try #require(URL(string: "\(base)/oauth/token?p=token-policy"))
            let jwksEndpoint = try #require(URL(string: "\(base)/discovery/v2.0/keys?p=jwks-policy"))
            let registrationEndpoint = try #require(URL(string: "\(base)/oidc/register?p=reg-policy"))
            let adapter = Self.makeProxy(configuration: OAuthConfiguration(
                issuer: issuerURL,
                authorizationEndpoint: issuerURL.appendingPathComponent("authorize"),
                tokenEndpoint: tokenEndpoint,
                jwksEndpoint: jwksEndpoint,
                registrationEndpoint: registrationEndpoint,
                transparentProxy: true,
                tokenValidator: { _ in true }))

            let requests = [
                "/oauth/token",
                "/oauth/token?state=a%2Bb",
                "/oauth/token?p=override&state=a%2Bb",
                "/oauth/token?%70=override&state=a%2Bb",
                "/oauth/register",
                "/oauth/register?p=override&state=a%2Bb",
                "/.well-known/jwks.json",
                "/.well-known/jwks.json?p=override&v=2"
            ]
            for target in requests {
                let exchange = await adapter.send(method: .get, path: target)
                #expect(exchange.status == .ok, "\(target)")
            }

            #expect(received.value == [
                "/oauth/token?p=token-policy",
                "/oauth/token?p=token-policy&state=a%2Bb",
                "/oauth/token?p=token-policy&state=a%2Bb",
                "/oauth/token?p=token-policy&state=a%2Bb",
                "/oidc/register?p=reg-policy",
                "/oidc/register?p=reg-policy&state=a%2Bb",
                "/discovery/v2.0/keys?p=jwks-policy",
                "/discovery/v2.0/keys?p=jwks-policy&v=2"
            ])
        })
    }

    @Test("A proxied root-relative Location keeps the issuer's non-default port and query",
          arguments: ["", "/tenant"])
    func relativeLocationRetainsIssuerPort(issuerPath: String) async throws {
        try await Self.withIssuer(configure: { issuer in
            issuer.addRoute(.get, "/*", handler: { _ in
                HTTPRouteResponse<Data?>(
                    status: .found,
                    headerFields: [.location: "/u/login?state=a%2Bb&ticket=t1"],
                    body: nil)
            })
        }, body: { issuer in
            let origin = "http://127.0.0.1:\(issuer.port)"
            let issuerURL = try #require(URL(string: origin + issuerPath))
            let adapter = Self.makeProxy(configuration: OAuthConfiguration(
                issuer: issuerURL,
                authorizationEndpoint: issuerURL.appendingPathComponent("authorize"),
                tokenEndpoint: issuerURL.appendingPathComponent("oauth/token"),
                transparentProxy: true,
                tokenValidator: { _ in true }))

            let exchange = await adapter.send(method: .get, path: "/oauth/resume?state=a%2Bb")
            #expect(exchange.status == .found)
            #expect(exchange.headerFields[.location] == "\(origin)/u/login?state=a%2Bb&ticket=t1")
        })
    }

    @Test("A Location that names its own host takes only the scheme from the issuer")
    func networkPathLocationTakesTheIssuersScheme() async throws {
        try await Self.withIssuer(configure: { issuer in
            issuer.addRoute(.get, "/*", handler: { _ in
                HTTPRouteResponse<Data?>(
                    status: .found,
                    headerFields: [.location: "//login.example/u/login?state=a%2Bb"],
                    body: nil)
            })
        }, body: { issuer in
            let issuerURL = try #require(URL(string: "http://127.0.0.1:\(issuer.port)/tenant"))
            let adapter = Self.makeProxy(configuration: OAuthConfiguration(
                issuer: issuerURL,
                authorizationEndpoint: issuerURL.appendingPathComponent("authorize"),
                tokenEndpoint: issuerURL.appendingPathComponent("oauth/token"),
                transparentProxy: true,
                tokenValidator: { _ in true }))

            let exchange = await adapter.send(method: .get, path: "/oauth/resume")
            #expect(exchange.status == .found)
            #expect(exchange.headerFields[.location] == "http://login.example/u/login?state=a%2Bb")
        })
    }

    @Test("Trace logs for query-bearing endpoints and relative redirects emit no URL query")
    func traceLogsOmitURLQueries() async throws {
        let mark = UUID().uuidString.filter { $0 != "-" }
        let endpointPolicy = "policy.\(mark)"
        let clientState = "a%2Bb.\(mark)"
        let redirectTicket = "ticket.\(mark)"
        var issuerPort = 0

        let log = try await TestLogRecording.record {
            try await Self.withIssuer(configure: { issuer in
                issuer.addRoute(.get, "/oauth/token", handler: { _ in
                    HTTPRouteResponse<Data?>.text("ok")
                })
                issuer.addRoute(.get, "/oauth/resume", handler: { _ in
                    HTTPRouteResponse<Data?>(
                        status: .found,
                        headerFields: [.location: "/u/login?ticket=\(redirectTicket)"],
                        body: nil)
                })
            }, body: { issuer in
                issuerPort = issuer.port
                let origin = "http://127.0.0.1:\(issuer.port)"
                let issuerURL = try #require(URL(string: origin))
                let adapter = Self.makeProxy(configuration: OAuthConfiguration(
                    issuer: issuerURL,
                    authorizationEndpoint: try #require(URL(string: "\(origin)/authorize?p=\(endpointPolicy)")),
                    tokenEndpoint: try #require(URL(string: "\(origin)/oauth/token?p=\(endpointPolicy)")),
                    transparentProxy: true,
                    tokenValidator: { _ in true }))

                let authorize = await adapter.send(
                    method: .get, path: "/authorize?state=\(clientState)&scope=openid")
                #expect(authorize.status == .found)

                let token = await adapter.send(method: .get, path: "/oauth/token?state=\(clientState)")
                #expect(token.status == .ok)

                let resume = await adapter.send(method: .get, path: "/oauth/resume?state=\(clientState)")
                #expect(resume.status == .found)
            })
        }

        let leaks = log.filter { $0.range(of: mark, options: .caseInsensitive) != nil }
        #expect(leaks == [])

        let expectedRedacted = [
            "http://127.0.0.1:\(issuerPort)/authorize?<redacted>",
            "http://127.0.0.1:\(issuerPort)/oauth/token?<redacted>",
            "http://127.0.0.1:\(issuerPort)/u/login?<redacted>"
        ]
        for snippet in expectedRedacted {
            #expect(log.contains { $0.contains(snippet) }, "Missing redacted log line for \(snippet)")
        }
    }
}
#endif
