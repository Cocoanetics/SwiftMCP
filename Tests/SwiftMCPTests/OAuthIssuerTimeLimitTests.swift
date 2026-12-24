//
//  OAuthIssuerTimeLimitTests.swift
//  SwiftMCP
//
//  An issuer that stalls holds a request for its configuration, signing keys, introspection,
//  user info or forwarding no longer than its time limit, and lets no token in.
//

#if Server
import Foundation
import HTTPTypes
import Testing
@testable import SwiftMCP

@Suite("OAuth issuer time limits", .tags(.unit), .loopbackShared, .timeLimit(.minutes(1)))
struct OAuthIssuerTimeLimitTests {
    /// How an issuer stalls.
    enum Stall: CaseIterable {
        /// It takes the request and never answers.
        case silent
        /// It sends its document and then one blank after another for half a minute: no gap is
        /// long enough for an idle timeout, and the complete response would do.
        case trickling
    }

    /// Runs `body` against an issuer that stalls every request for `path`. `requests` counts them.
    private static func withIssuer(
        _ stall: Stall,
        _ method: HTTPRequest.Method,
        _ path: String,
        document: Data,
        _ body: (_ issuer: URL, _ requests: HTTPTransportBox<Int>) async throws -> Void
    ) async throws {
        let requests = HTTPTransportBox(0)
        let issuer = HTTPSSETransport(host: "127.0.0.1", port: 0)
        issuer.addRoute(method, path, handler: { _ in
            requests.modify { $0 += 1 }
            if stall == .silent {
                // Ends when the server cancels its handlers.
                let never = AsyncStream<Never> { _ in }
                for await _ in never {}
            }
            // The trickle ends, so that a missing limit fails a test instead of hanging it: the
            // fetch of signing keys is shared and does not end with the test that asked for it.
            let sent = HTTPTransportBox(0)
            let chunks = AsyncStream<Data>(unfolding: {
                try? await Task.sleep(nanoseconds: 20_000_000)
                sent.modify { $0 += 1 }
                switch sent.value {
                case 1: return document
                case ...1500: return Data(" ".utf8)
                default: return nil
                }
            })
            return HTTPRouteResponse(status: .ok, headerFields: [.contentType: "application/json"], body: chunks)
        })
        try await issuer.start()
        do {
            try await body(URL(string: "http://127.0.0.1:\(issuer.port)")!, requests)
            if stall == .trickling {
                // Giving up must end the transfer, not leave it running in the background. A
                // silent issuer cannot tell, because it does not send anything.
                #expect(await HTTPTransportTestHelpers.waitForCondition { issuer.adapterConnectionCount == 0 })
            }
            try await issuer.stop()
        } catch {
            try? await issuer.stop()
            throw error
        }
    }

    /// The limit for what the validation of a token waits for in these tests.
    private static let validationTimeLimit = 0.5

    /// Runs `operation` with short limits and expects it to end at one of them: not before,
    /// which would mean that the issuer did not stall, and not at the 60 s `URLRequest`
    /// allows by default.
    private static func endingAtLimit<Result: Sendable>(
        _ operation: () async throws -> Result
    ) async rethrows -> Result {
        let start = ProcessInfo.processInfo.systemUptime
        let result = try await IssuerTimeLimit.$discovery.withValue(0.5) {
            try await IssuerTimeLimit.$forwarding.withValue(0.5) { try await operation() }
        }
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        #expect(elapsed > 0.4 && elapsed < 30)
        return result
    }

    private static func transport(
        issuer: URL,
        mode: OAuthConfiguration.Mode,
        introspectionEndpoint: URL? = nil,
        tokenValidator: (@Sendable (String?) async -> Bool)? = nil
    ) -> HTTPSSETransport {
        let transport = HTTPSSETransport(server: Calculator(), port: 0)
        transport.oauthConfiguration = OAuthConfiguration(
            issuer: issuer,
            authorizationEndpoint: issuer.appendingPathComponent("authorize"),
            tokenEndpoint: issuer.appendingPathComponent("token"),
            introspectionEndpoint: introspectionEndpoint,
            jwksEndpoint: issuer.appendingPathComponent("jwks"),
            resource: OAuthResourceServerTests.resource,
            mode: mode,
            validationTimeLimit: validationTimeLimit,
            tokenValidator: tokenValidator)
        return transport
    }

    private static func isAuthorized(_ result: HTTPSSETransport.AuthorizationResult) -> Bool {
        if case .authorized = result { true } else { false }
    }

    @Test("An issuer whose configuration is not there in time counts as unavailable", arguments: Stall.allCases)
    func configuration(stall: Stall) async throws {
        let document = Data("""
            {"issuer":"https://issuer.example.test","authorization_endpoint":"https://issuer.example.test/authorize",
             "token_endpoint":"https://issuer.example.test/token","jwks_uri":"https://issuer.example.test/jwks"}
            """.utf8)
        try await Self.withIssuer(
            stall, .get, "/.well-known/openid-configuration", document: document
        ) { issuer, _ in
            let configuration = await Self.endingAtLimit { await OAuthConfiguration(issuer: issuer) }
            #expect(configuration == nil)
        }
    }

    @Test("A token is refused if the issuer's signing keys are not there in time", arguments: Stall.allCases)
    func signingKeys(stall: Stall) async throws {
        let signer = try OAuthResourceServerTests.Signer()
        let document = try JSONEncoder().encode(signer.keySet)
        try await Self.withIssuer(stall, .get, "/jwks", document: document) { issuer, _ in
            let transport = Self.transport(issuer: issuer, mode: .externalAuthorizationServer)
            let token = try signer.token(issuer: issuer.absoluteString)
            let result = await Self.endingAtLimit { await transport.authorize(token, sessionID: nil) }
            #expect(!Self.isAuthorized(result))

            // The keys were all that was missing.
            let cache = try #require(transport.oauthConfiguration?.jwtValidator?.jwksCache)
            await cache.seed(signer.keySet, for: issuer.appendingPathComponent("jwks"))
            #expect(Self.isAuthorized(await transport.authorize(token, sessionID: nil)))
        }
    }

    @Test("Validations that wait for the same signing keys share one fetch and its failure")
    func sharedKeyFetch() async throws {
        try await Self.withIssuer(.silent, .get, "/jwks", document: Data()) { issuer, requests in
            let errors = await Self.endingAtLimit {
                let fetches = await Self.startFetches(8, of: issuer.appendingPathComponent("jwks"), in: JWKSCache(
                    fetchTimeLimit: Self.validationTimeLimit))
                var errors: [URLError.Code?] = []
                for fetch in fetches {
                    let error = await #expect(throws: URLError.self) { try await fetch.value }
                    errors.append(error?.code)
                }
                return errors
            }
            #expect(errors == Array(repeating: .timedOut, count: 8))
            #expect(requests.value <= 1, "0 if the limit was over before the request got there")
        }
    }

    /// Queues `count` fetches on the cache's actor at once, so that none can end before
    /// all of them have asked.
    private static func startFetches(
        _ count: Int, of url: URL, in cache: isolated JWKSCache
    ) -> [Task<JSONWebKeySet, any Error>] {
        (0..<count).map { _ in Task { try await cache.getJWKS(at: url) } }
    }

    @Test("Right after a failed fetch of signing keys no other one starts, and tokens are refused at once")
    func pauseAfterFailedKeyFetch() async throws {
        try await Self.withIssuer(.silent, .get, "/jwks", document: Data()) { issuer, requests in
            let url = issuer.appendingPathComponent("jwks")
            let cache = JWKSCache(fetchTimeLimit: Self.validationTimeLimit)
            await #expect(throws: URLError.self) { try await cache.getJWKS(at: url) }

            let now = Date()
            for _ in 0..<20 {
                await #expect(throws: JWTError.self) { try await cache.getJWKS(at: url, now: now) }
            }
            #expect(requests.value <= 1, "0 if the limit was over before the request got there")

            // A little later the issuer gets another chance, and also if the clock was set back.
            for now in [now.addingTimeInterval(6), now.addingTimeInterval(-3600)] {
                await #expect(throws: URLError.self) { try await cache.getJWKS(at: url, now: now) }
            }
        }
    }

    @Test("No value for the time limit stops the server", arguments: [TimeInterval.infinity, .nan, -1])
    func unusualLimit(limit: TimeInterval) async throws {
        try await OAuthUserInfoTests.withIssuer { issuer, _ in
            let configuration = OAuthConfiguration(
                issuer: issuer,
                authorizationEndpoint: issuer.appendingPathComponent("authorize"),
                tokenEndpoint: issuer.appendingPathComponent("token"),
                introspectionEndpoint: issuer.appendingPathComponent("introspect"),
                validationTimeLimit: limit)
            let isValid = await configuration.validate(token: "alice-1")
            if limit == .infinity { #expect(isValid) }
        }
    }

    @Test("A token is refused if its introspection is not there in time", arguments: Stall.allCases)
    func introspection(stall: Stall) async throws {
        let document = Data(#"{"active":true}"#.utf8)
        try await Self.withIssuer(stall, .post, "/introspect", document: document) { issuer, _ in
            let transport = Self.transport(
                issuer: issuer, mode: .externalAuthorizationServer,
                introspectionEndpoint: issuer.appendingPathComponent("introspect"))
            let result = await Self.endingAtLimit { await transport.authorize("opaque", sessionID: nil) }
            #expect(!Self.isAuthorized(result))
        }
    }

    @Test("User info that is not there in time is missing, and proves no subject", arguments: Stall.allCases)
    func userInfo(stall: Stall) async throws {
        let document = Data(#"{"sub":"alice"}"#.utf8)
        try await Self.withIssuer(stall, .get, "/userinfo", document: document) { issuer, _ in
            let transport = Self.transport(issuer: issuer, mode: .proxy, tokenValidator: { _ in true })
            let sessionID = UUID()
            let session = await transport.sessionManager.session(id: sessionID)

            let first = await Self.endingAtLimit { await transport.authorize("alice-1", sessionID: sessionID) }
            #expect(Self.isAuthorized(first), "validation accepted the token, the user info is only a bonus")
            #expect(await session.userInfo == nil)

            // Only user info could tell that the refreshed token still speaks for the same user.
            await session.setAccessTokenSubject("alice")
            let refreshed = await Self.endingAtLimit { await transport.authorize("alice-2", sessionID: sessionID) }
            #expect(!Self.isAuthorized(refreshed))
            #expect(await session.accessToken == "alice-1")
        }
    }

    @Test("A forwarded request fails if the issuer has not answered it in time", arguments: Stall.allCases)
    func forwarding(stall: Stall) async throws {
        let document = Data(#"{"access_token":"opaque","token_type":"Bearer"}"#.utf8)
        try await Self.withIssuer(stall, .post, "/token", document: document) { issuer, _ in
            let transport = Self.transport(issuer: issuer, mode: .proxy, tokenValidator: { _ in true })
            let response = try await Self.endingAtLimit {
                try await transport.handleOAuthProxy(
                    request: OAuthModeTests.request(.post, "/oauth/token", body: "grant_type=authorization_code"))
            }
            #expect(response.status == .internalServerError)
            #expect(await transport.sessionManager.session(forToken: "opaque") == nil)
        }
    }
}
#endif
