//
//  OAuthIntrospectionTests.swift
//  SwiftMCP
//
//  An issuer that introspects tokens only for its own client (RFC 7662 §2.1): it gets the
//  token unchanged, and the client's credentials the way it asks for them.
//

#if Server
import Foundation
import HTTPTypes
import Testing
@testable import SwiftMCP

@Suite("OAuth introspection", .tags(.unit), .loopbackShared, .timeLimit(.minutes(1)))
struct OAuthIntrospectionTests {
    // All three contain characters that mean something in a form or in HTTP Basic.
    private static let token = "a+b/c&d%25=="
    private static let clientID = "client:1+2"
    private static let clientSecret = "s&cret=%/+ü"

    /// How the client authenticated in one request.
    struct Credentials: Equatable {
        var basic: [String]?
        var clientID: String?
        var clientSecret: String?

        static let basic = Credentials(basic: [OAuthIntrospectionTests.clientID, OAuthIntrospectionTests.clientSecret])
        static let form = Credentials(
            clientID: OAuthIntrospectionTests.clientID, clientSecret: OAuthIntrospectionTests.clientSecret)
    }

    /// Runs `body` with an issuer that knows ``token``, but tells only a client that
    /// authenticates as `expected`. Its metadata names `methods`, and it publishes `keySet`.
    /// `introspected` collects the tokens it is asked about.
    private static func withIssuer(
        expecting expected: Credentials,
        methods: [String]? = nil,
        keySet: JSONWebKeySet = JSONWebKeySet(keys: []),
        introspected: HTTPTransportBox<[String?]> = HTTPTransportBox([]),
        _ body: (_ issuer: URL) async throws -> Void
    ) async throws {
        let issuer = HTTPSSETransport(host: "127.0.0.1", port: 0)
        issuer.addRoute(.get, "/jwks", handler: { _ in
            HTTPRouteResponse<Data?>(status: .ok, headerFields: [:], body: try JSONEncoder().encode(keySet))
        })
        issuer.addRoute(.post, "/introspect", handler: { request in
            let form = Self.fields(request.body)
            introspected.modify { $0.append(form["token"]) }
            let presented = Credentials(
                basic: Self.basicCredentials(request.headerFields[.authorization]),
                clientID: form["client_id"], clientSecret: form["client_secret"])
            guard presented == expected else {
                return HTTPRouteResponse<Data?>(status: .unauthorized, headerFields: [:], body: nil)
            }
            let active = #"{"active":\#(form["token"] == Self.token)}"#
            return HTTPRouteResponse<Data?>(status: .ok, headerFields: [:], body: Data(active.utf8))
        })
        issuer.addRoute(.get, "/.well-known/openid-configuration", handler: { request in
            let base = "http://\(request.header("Host") ?? "")"
            var document: [String: Any] = [
                "issuer": base, "authorization_endpoint": "\(base)/authorize", "token_endpoint": "\(base)/token",
                "jwks_uri": "\(base)/jwks", "introspection_endpoint": "\(base)/introspect"
            ]
            document["introspection_endpoint_auth_methods_supported"] = methods
            return HTTPRouteResponse<Data?>(
                status: .ok, headerFields: [:], body: try JSONSerialization.data(withJSONObject: document))
        })
        try await issuer.start()
        do {
            try await body(URL(string: "http://127.0.0.1:\(issuer.port)")!)
            try await issuer.stop()
        } catch {
            try? await issuer.stop()
            throw error
        }
    }

    /// The fields of an `application/x-www-form-urlencoded` body, in which a `+` is a space.
    private static func fields(_ body: Data?) -> [String: String] {
        var components = URLComponents()
        components.percentEncodedQuery = String(bytes: body ?? Data(), encoding: .utf8)?
            .replacingOccurrences(of: "+", with: "%20")
        return Dictionary((components.queryItems ?? []).map { ($0.name, $0.value ?? "") }) { $1 }
    }

    /// The ID and the secret in an `Authorization: Basic` header, form-decoded as RFC 6749 asks.
    private static func basicCredentials(_ header: String?) -> [String]? {
        guard let header, header.hasPrefix("Basic "), let data = Data(base64Encoded: String(header.dropFirst(6))),
              let text = String(bytes: data, encoding: .utf8) else {
            return nil
        }
        return text.split(separator: ":", omittingEmptySubsequences: false).map {
            $0.replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? ""
        }
    }

    private static func configuration(
        issuer: URL, clientID: String? = clientID, clientSecret: String? = clientSecret, methods: [String]? = nil
    ) -> OAuthConfiguration {
        OAuthConfiguration(
            issuer: issuer,
            authorizationEndpoint: issuer.appendingPathComponent("authorize"),
            tokenEndpoint: issuer.appendingPathComponent("token"),
            introspectionEndpoint: issuer.appendingPathComponent("introspect"),
            clientID: clientID,
            clientSecret: clientSecret,
            introspectionAuthMethods: methods)
    }

    @Test("The client's credentials go with the introspection, as form fields only if the issuer wants no other way",
          arguments: [
            (nil, .basic),
            (["client_secret_post", "client_secret_basic"], .basic),
            (["private_key_jwt"], .basic),
            (["client_secret_post"], .form)
          ] as [([String]?, Credentials)])
    func clientCredentials(methods: [String]?, expected: Credentials) async throws {
        try await Self.withIssuer(expecting: expected) { issuer in
            let configuration = Self.configuration(issuer: issuer, methods: methods)
            #expect(await configuration.validate(token: Self.token))
            #expect(await !configuration.validate(token: Self.token + "x"))
        }
    }

    @Test("A client without a secret names itself in the form, and one without an ID does not authenticate")
    func incompleteCredentials() async throws {
        try await Self.withIssuer(expecting: Credentials(clientID: Self.clientID)) { issuer in
            #expect(await Self.configuration(issuer: issuer, clientSecret: nil).validate(token: Self.token))
        }
        try await Self.withIssuer(expecting: Credentials()) { issuer in
            #expect(await Self.configuration(issuer: issuer, clientID: nil).validate(token: Self.token))
        }
    }

    @Test("The issuer's published configuration tells how its client authenticates", arguments: [
        (nil, .basic), (["client_secret_post"], .form)
    ] as [([String]?, Credentials)])
    func publishedConfiguration(methods: [String]?, expected: Credentials) async throws {
        try await Self.withIssuer(expecting: expected, methods: methods) { issuer in
            let configuration = try #require(await OAuthConfiguration(
                issuer: issuer, clientID: Self.clientID, clientSecret: Self.clientSecret, validationTimeLimit: 20))
            #expect(await configuration.validate(token: Self.token))
            #expect(configuration.validationTimeLimit == 20)
        }
    }

    @Test("The JSON configuration can name the ways to authenticate and the time limit")
    func jsonConfiguration() async throws {
        let json = """
            {"issuer":"https://issuer.example.test","authorization_endpoint":"https://issuer.example.test/authorize",
             "token_endpoint":"https://issuer.example.test/token","audience":"api"
            """
        func configuration(_ more: String) throws -> OAuthConfiguration {
            try JSONDecoder().decode(JSONOAuthConfiguration.self, from: Data((json + more).utf8)).toOAuthConfiguration()
        }

        let plain = try configuration("}")
        #expect(plain.introspectionAuthMethods == nil)
        #expect(plain.validationTimeLimit == 5)
        #expect(await plain.jwtValidator?.jwksCache.fetchTimeLimit == 5)

        let extended = try configuration("""
            ,"introspection_endpoint_auth_methods_supported":["client_secret_post"],"validation_time_limit":20}
            """)
        #expect(extended.introspectionAuthMethods == ["client_secret_post"])
        #expect(extended.validationTimeLimit == 20)
        #expect(await extended.jwtValidator?.jwksCache.fetchTimeLimit == 20)
    }
}

// MARK: - JWTs of an issuer with an introspection endpoint

extension OAuthIntrospectionTests {
    private static func jwt(header: String) -> String {
        [header, #"{"aud":"api"}"#, "signature"].map { Data($0.utf8).base64URLEncodedString() }.joined(separator: ".")
    }

    @Test("Without a client ID the issuer's keys decide about its JWTs, and introspection about other tokens")
    func issuerKeys() async throws {
        let signer = try OAuthResourceServerTests.Signer()
        let introspected = HTTPTransportBox<[String?]>([])
        try await Self.withIssuer(
            expecting: Credentials(), keySet: signer.keySet, introspected: introspected
        ) { issuer in
            let configuration = try #require(await OAuthConfiguration(
                issuer: issuer, audience: "api", validationTimeLimit: 20))
            let valid = try signer.token(issuer: issuer.absoluteString, audience: "api")
            let forOtherAudience = try signer.token(issuer: issuer.absoluteString, audience: "other")
            let byOtherIssuer = try OAuthResourceServerTests.Signer()
                .token(issuer: issuer.absoluteString, audience: "api")
            #expect(await configuration.validate(token: valid))
            #expect(await !configuration.validate(token: forOtherAudience))
            #expect(await !configuration.validate(token: byOtherIssuer))
            #expect(introspected.value == [])

            #expect(await configuration.validate(token: Self.token))
            let others = [
                #"{"alg":"RS256","typ":"JWT"}"#, #"{"alg":"RS256","kid":"key"}"#,
                #"{"alg":"ES256","typ":"JWT","kid":"key"}"#
            ].map(Self.jwt)
            for other in others { #expect(await !configuration.validate(token: other)) }
            #expect(introspected.value == [Self.token] + others)
            #expect(configuration.authorizationServerMetadata().introspection_endpoint
                == issuer.appendingPathComponent("introspect").absoluteString)
        }
    }

    @Test("With a client ID, or without an audience, JWTs are introspected as well", arguments: [
        (nil, nil), (nil, clientID), ("api", clientID)
    ] as [(String?, String?)])
    func introspectedJWT(audience: String?, clientID: String?) async throws {
        let signer = try OAuthResourceServerTests.Signer()
        let introspected = HTTPTransportBox<[String?]>([])
        try await Self.withIssuer(
            expecting: Credentials(clientID: clientID), keySet: signer.keySet, introspected: introspected
        ) { issuer in
            let configuration = try #require(await OAuthConfiguration(
                issuer: issuer, audience: audience, clientID: clientID, validationTimeLimit: 20))
            let token = try signer.token(issuer: issuer.absoluteString, audience: "api")
            #expect(await !configuration.validate(token: token), "the issuer does not know it")
            #expect(introspected.value == [token])
        }
    }

    @Test("At an endpoint that the app sets itself, JWTs are introspected without a client ID, too")
    func introspectedJWTAtOwnEndpoint() async throws {
        let signer = try OAuthResourceServerTests.Signer()
        let introspected = HTTPTransportBox<[String?]>([])
        try await Self.withIssuer(
            expecting: Credentials(), keySet: signer.keySet, introspected: introspected
        ) { issuer in
            let configuration = OAuthConfiguration(
                issuer: issuer,
                authorizationEndpoint: issuer.appendingPathComponent("authorize"),
                tokenEndpoint: issuer.appendingPathComponent("token"),
                introspectionEndpoint: issuer.appendingPathComponent("introspect"),
                jwksEndpoint: issuer.appendingPathComponent("jwks"),
                audience: "api")
            let token = try signer.token(issuer: issuer.absoluteString, audience: "api")
            #expect(await !configuration.validate(token: token), "the issuer does not know it")
            #expect(introspected.value == [token])
        }
    }
}

// MARK: - Audience in introspection responses

extension OAuthIntrospectionTests {
    /// Runs `body` with an issuer whose introspection endpoint answers every request with `json`.
    private static func withIntrospectionAnswer(
        _ json: String,
        _ body: (_ issuer: URL) async throws -> Void
    ) async throws {
        let issuer = HTTPSSETransport(host: "127.0.0.1", port: 0)
        issuer.addRoute(.post, "/introspect", handler: { _ in
            HTTPRouteResponse<Data?>(status: .ok, headerFields: [:], body: Data(json.utf8))
        })
        try await issuer.start()
        do {
            try await body(URL(string: "http://127.0.0.1:\(issuer.port)")!)
            try await issuer.stop()
        } catch {
            try? await issuer.stop()
            throw error
        }
    }

    private static func audienceConfiguration(
        issuer: URL,
        audience: String? = nil,
        resource: URL? = nil,
        mode: OAuthConfiguration.Mode = .proxy
    ) -> OAuthConfiguration {
        OAuthConfiguration(
            issuer: issuer,
            authorizationEndpoint: issuer.appendingPathComponent("authorize"),
            tokenEndpoint: issuer.appendingPathComponent("token"),
            introspectionEndpoint: issuer.appendingPathComponent("introspect"),
            audience: audience,
            resource: resource,
            mode: mode)
    }

    @Test("An introspected token with the expected audience is accepted, whether aud is a string or a list",
          arguments: [
            #"{"active":true,"aud":"https://mcp.example.com/mcp"}"#,
            #"{"active":true,"aud":["https://other.example.com","https://mcp.example.com/mcp"]}"#
          ])
    func matchingAudience(answer: String) async throws {
        let resource = try #require(URL(string: "https://mcp.example.com/mcp"))
        try await Self.withIntrospectionAnswer(answer) { issuer in
            for mode in [OAuthConfiguration.Mode.proxy, .externalAuthorizationServer] {
                let byAudience = Self.audienceConfiguration(
                    issuer: issuer, audience: resource.absoluteString, mode: mode)
                #expect(await byAudience.validate(token: Self.token))

                let byResource = Self.audienceConfiguration(
                    issuer: issuer, resource: resource, mode: mode)
                #expect(await byResource.validate(token: Self.token))
            }
        }
    }

    @Test("An explicit audience overrides resource when checking an introspected aud")
    func explicitAudienceOverridesResource() async throws {
        let resource = try #require(URL(string: "https://mcp.example.com/mcp"))
        try await Self.withIntrospectionAnswer(#"{"active":true,"aud":"client-123"}"#) { issuer in
            let withResourceOnly = Self.audienceConfiguration(issuer: issuer, resource: resource)
            #expect(await !withResourceOnly.validate(token: Self.token))

            let withAudienceOverride = Self.audienceConfiguration(
                issuer: issuer, audience: "client-123", resource: resource)
            #expect(await withAudienceOverride.validate(token: Self.token))
        }
    }

    @Test("An introspected token for another audience is refused in both modes",
          arguments: [
            #"{"active":true,"aud":"https://other.example.com/mcp"}"#,
            #"{"active":true,"aud":["https://other.example.com/mcp","https://third.example.com"]}"#,
            #"{"active":true,"aud":[]}"#,
            #"{"active":true,"aud":123}"#,
            #"{"active":true,"aud":["https://mcp.example.com/mcp",123]}"#
          ])
    func mismatchedAudience(answer: String) async throws {
        let resource = try #require(URL(string: "https://mcp.example.com/mcp"))
        try await Self.withIntrospectionAnswer(answer) { issuer in
            for mode in [OAuthConfiguration.Mode.proxy, .externalAuthorizationServer] {
                let byAudience = Self.audienceConfiguration(
                    issuer: issuer, audience: resource.absoluteString, mode: mode)
                #expect(await !byAudience.validate(token: Self.token))

                let byResource = Self.audienceConfiguration(
                    issuer: issuer, resource: resource, mode: mode)
                #expect(await !byResource.validate(token: Self.token))
            }
        }
    }

    @Test("An introspection answer without aud is accepted",
          arguments: [#"{"active":true}"#, #"{"active":true,"aud":null}"#])
    func missingAudience(answer: String) async throws {
        let resource = try #require(URL(string: "https://mcp.example.com/mcp"))
        try await Self.withIntrospectionAnswer(answer) { issuer in
            for mode in [OAuthConfiguration.Mode.proxy, .externalAuthorizationServer] {
                let configuration = Self.audienceConfiguration(
                    issuer: issuer, audience: resource.absoluteString, mode: mode)
                #expect(await configuration.validate(token: Self.token))
            }
        }
    }

    @Test("Without audience or resource configured, an introspected token is accepted whatever aud says",
          arguments: [
            #"{"active":true,"aud":"https://other.example.com/mcp"}"#,
            #"{"active":true,"aud":["a","b"]}"#,
            #"{"active":true,"aud":[]}"#,
            #"{"active":true,"aud":123}"#
          ])
    func unconfiguredAudience(answer: String) async throws {
        try await Self.withIntrospectionAnswer(answer) { issuer in
            for mode in [OAuthConfiguration.Mode.proxy, .externalAuthorizationServer] {
                let configuration = Self.audienceConfiguration(issuer: issuer, mode: mode)
                #expect(await configuration.validate(token: Self.token))
            }
        }
    }
}
#endif
