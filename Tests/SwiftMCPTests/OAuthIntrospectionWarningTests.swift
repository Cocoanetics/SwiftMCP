//
//  OAuthIntrospectionWarningTests.swift
//  SwiftMCP
//
//  If the issuer does not introspect tokens, the log says why: once a minute, and without the
//  token or the server's secret.
//

#if Server
import Foundation
import HTTPTypes
import Testing
@testable import SwiftMCP

/// One test at a time, because each of them starts a server. The curl in Swift's SDK for Android
/// cannot use a descriptor above 1,023: once all suites together have that many open, it connects
/// to no server any more.
@Suite("Warnings about failed introspections", .tags(.unit), .serialized, .loopbackShared, .timeLimit(.minutes(1)))
struct OAuthIntrospectionWarningTests {
    private static let token = "a+b/c&d%25=="
    private static let clientSecret = "s&cret"

    /// - Parameter uptime: Stands in for the system's uptime, which decides when to warn again
    private static func configuration(
        issuer: URL, audience: String? = nil, resource: URL? = nil, requiredScopes: [String] = [],
        validationTimeLimit: TimeInterval = 20, uptime: HTTPTransportBox<TimeInterval>? = nil
    ) -> OAuthConfiguration {
        var configuration = OAuthConfiguration(
            issuer: issuer,
            authorizationEndpoint: issuer.appendingPathComponent("authorize"),
            tokenEndpoint: issuer.appendingPathComponent("token"),
            introspectionEndpoint: issuer.appendingPathComponent("introspect"),
            audience: audience,
            clientID: "client",
            clientSecret: clientSecret,
            resource: resource,
            requiredScopes: requiredScopes,
            validationTimeLimit: validationTimeLimit)
        if let uptime { configuration.introspectionWarnings = IntrospectionWarnings { uptime.value } }
        return configuration
    }

    /// Runs `body` with a server that answers every request for an introspection with `status`
    /// and `json`, or not at all if there is no `json`. Before that it calls `onRequest`.
    private static func withIssuer(
        answering status: HTTPResponse.Status,
        _ json: String?,
        onRequest: @escaping @Sendable () -> Void = {},
        _ body: (_ issuer: URL) async throws -> Void
    ) async throws {
        let issuer = HTTPSSETransport(host: "127.0.0.1", port: 0)
        issuer.addRoute(.post, "/introspect", handler: { _ in
            onRequest()
            if json == nil {
                // Ends when the server cancels its handlers.
                let never = AsyncStream<Never> { _ in }
                for await _ in never {}
            }
            return HTTPRouteResponse<Data?>(status: status, headerFields: [:], body: json.map { Data($0.utf8) })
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

    /// Introspects the token `times` times at once, and returns the warnings about the issuer.
    /// Other tests log at the same time.
    private static func warnings(
        introspecting times: Int = 1, with configuration: OAuthConfiguration
    ) async throws -> [String] {
        let endpoint = try #require(configuration.introspectionEndpoint)
        return await TestLogRecording.record {
            await withTaskGroup(of: Void.self) { group in
                for _ in 1...times {
                    group.addTask {
                        #expect(await !configuration.introspect(token, at: endpoint).isValid)
                    }
                }
            }
        }.filter {
            $0.hasPrefix("warning com.cocoanetics.SwiftMCP.OAuth: ")
                && $0.contains(" \(configuration.issuer.absoluteString) ")
        }
    }

    @Test("A wrong secret is logged once a minute, for however many requests")
    func wrongSecret() async throws {
        let uptime = HTTPTransportBox<TimeInterval>(1_000)
        try await Self.withIssuer(answering: .unauthorized, #"{"error":"invalid_client"}"#) { issuer in
            let configuration = Self.configuration(issuer: issuer, uptime: uptime)
            for (now, expected) in [(1_000, 1), (1_059, 0), (1_060, 1), (1_119, 0)] {
                uptime.value = TimeInterval(now)
                let warnings = try await Self.warnings(introspecting: 20, with: configuration)
                #expect(warnings.count == expected, "at \(now)")
                #expect(warnings.allSatisfy {
                    $0.contains(#"failed: HTTP 401, error "invalid_client". Check clientID and clientSecret "#)
                })
            }
        }
    }

    @Test("The minute counts from when a warning is written, however long the issuer took to answer")
    func slowAnswers() async throws {
        let uptime = HTTPTransportBox<TimeInterval>(0)
        let answered = HTTPTransportBox<TimeInterval>(0)
        let passTime: @Sendable () -> Void = { uptime.value = answered.value }
        try await Self.withIssuer(answering: .unauthorized, "{}", onRequest: passTime) { issuer in
            let configuration = Self.configuration(issuer: issuer, uptime: uptime)
            for (start, end, expected) in [(0, 4, 1), (60, 60, 0), (61, 64, 1), (64, 123, 0), (100, 124, 1)] {
                uptime.value = TimeInterval(start)
                answered.value = TimeInterval(end)
                let warnings = try await Self.warnings(with: configuration)
                #expect(warnings.count == expected, "asked at \(start), answered at \(end)")
            }
        }
    }

    @Test("Of an error that is no code of OAuth the log says only that there was one", arguments: [
        "bad secret s&cret", "bad secret s%26cret (100%)", "bad secret s%2526cret", "bad secret s&amp;cret",
        "bad secret cyZjcmV0", "bad token a%2Bb%2Fc%26d%2525%3D%3D (100%)", "invalid_client: s&cret",
        "invalid_client\ninvalid_client", "Not Found", "", String(repeating: "x", count: 1_000)
    ])
    func undefinedError(error: String) async throws {
        let json = try JSONEncoder().encode(["error": error, "error_description": Self.clientSecret])
        try await Self.withIssuer(answering: .unauthorized, String(bytes: json, encoding: .utf8)) { issuer in
            let warnings = try await Self.warnings(with: Self.configuration(issuer: issuer))
            #expect(warnings == ["""
                warning com.cocoanetics.SwiftMCP.OAuth: OAuth refused a token because its introspection at \
                \(issuer.absoluteString) failed: HTTP 401 with an error that OAuth does not define. Check clientID \
                and clientSecret of the OAuthConfiguration. This is logged at most once a minute. [:]
                """])
        }
    }

    @Test("The clientID and clientSecret are only mentioned if they can be the reason", arguments: [
        (400, "invalid_client", ". Check clientID and "), (403, "insufficient_scope", ". This is logged "),
        (503, "temporarily_unavailable", ". This is logged ")
    ])
    func definedError(status: Int, error: String, next: String) async throws {
        try await Self.withIssuer(answering: .init(code: status), #"{"error":"\#(error)"}"#) { issuer in
            let warnings = try await Self.warnings(with: Self.configuration(issuer: issuer))
            #expect(warnings.first?.contains("failed: HTTP \(status), error \"\(error)\"\(next)") == true)
        }
    }

    @Test("An issuer that gives no usable answer is logged as well")
    func noUsableAnswer() async throws {
        try await Self.withIssuer(answering: .ok, #"{"scope":"mcp"}"#) { issuer in
            let configuration = Self.configuration(issuer: issuer)
            let warnings = try await Self.warnings(with: configuration)
            #expect(warnings.first?.contains(#"failed: HTTP 200 without "active". "#) == true)
            #expect(try await Self.warnings(with: configuration) == [])
        }
        try await Self.withIssuer(answering: .ok, nil) { issuer in
            let configuration = Self.configuration(issuer: issuer, validationTimeLimit: 0.2)
            let warnings = try await Self.warnings(with: configuration)
            #expect(warnings.first?.contains("failed: no complete answer within 0.2 seconds. ") == true)
        }
        // Fails before anything is sent. Windows can need more than 20 seconds to find a port closed.
        let configuration = Self.configuration(issuer: try #require(URL(string: "unsupported://127.0.0.1")))
        let warnings = try await Self.warnings(with: configuration)
        #expect(warnings.first?.contains("failed: no answer (URLError -1002") == true)
    }

    @Test("An issuer that refuses the token itself is not logged", arguments: [
        #"{"active":false}"#,
        #"{"active":false,"aud":"other"}"#,
        #"{"active":true,"scope":"other"}"#,
        #"{"active":true,"scope":"other","aud":"other"}"#
    ])
    func refusedToken(answer: String) async throws {
        try await Self.withIssuer(answering: .ok, answer) { issuer in
            let warnings = try await Self.warnings(
                with: Self.configuration(issuer: issuer, audience: "api", requiredScopes: ["mcp"]))
            #expect(warnings == [])
        }
    }

    @Test("A mismatched audience is logged once a minute with expected and issuer audiences, never the token",
          arguments: [
            (#"{"active":true,"aud":"client-123"}"#, #""client-123""#),
            (#"{"active":true,"aud":["other","third"]}"#, #"["other", "third"]"#),
            (#"{"active":true,"aud":[]}"#, "[]"),
            (#"{"active":true,"aud":42}"#, "neither a string nor a list of strings")
          ])
    func mismatchedAudienceWarning(answer: String, reported: String) async throws {
        let uptime = HTTPTransportBox<TimeInterval>(1_000)
        let resource = try #require(URL(string: "https://mcp.example.com/mcp"))
        try await Self.withIssuer(answering: .ok, answer) { issuer in
            let configuration = Self.configuration(issuer: issuer, resource: resource, uptime: uptime)
            for (now, expected) in [(1_000, 1), (1_059, 0), (1_060, 1)] {
                uptime.value = TimeInterval(now)
                let warnings = try await Self.warnings(introspecting: 5, with: configuration)
                #expect(warnings.count == expected, "at \(now)")
                for line in warnings {
                    #expect(line.contains(#"expected "https://mcp.example.com/mcp", issuer gave \#(reported)."#))
                    #expect(!line.contains(Self.token))
                    #expect(!line.contains(Self.clientSecret))
                }
            }
        }
    }

    @Test("A client that hangs up during the check is not logged")
    func clientHangsUp() async throws {
        let requests = HTTPTransportBox(0)
        let count: @Sendable () -> Void = { requests.modify { $0 += 1 } }
        try await Self.withIssuer(answering: .ok, nil, onRequest: count) { issuer in
            let check = Task { try await Self.warnings(with: Self.configuration(issuer: issuer)) }
            #expect(await HTTPTransportTestHelpers.waitForCondition { requests.value == 1 })
            check.cancel()
            let warnings = try await check.value
            #expect(warnings == [])
        }
    }
}
#endif
