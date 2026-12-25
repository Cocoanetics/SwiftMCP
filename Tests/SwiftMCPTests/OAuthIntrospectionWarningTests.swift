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

@Suite("Warnings about failed introspections", .tags(.unit), .loopbackShared, .timeLimit(.minutes(1)))
struct OAuthIntrospectionWarningTests {
    // All three contain characters that mean something in a form or in HTTP Basic.
    private static let token = "a+b/c&d%25=="
    private static let clientID = "client:1+2"
    private static let clientSecret = "s&cret=%/+ü"

    private static func configuration(
        issuer: URL, clientSecret: String = clientSecret, requiredScopes: [String] = [],
        validationTimeLimit: TimeInterval = 20
    ) -> OAuthConfiguration {
        OAuthConfiguration(
            issuer: issuer,
            authorizationEndpoint: issuer.appendingPathComponent("authorize"),
            tokenEndpoint: issuer.appendingPathComponent("token"),
            introspectionEndpoint: issuer.appendingPathComponent("introspect"),
            clientID: clientID,
            clientSecret: clientSecret,
            requiredScopes: requiredScopes,
            validationTimeLimit: validationTimeLimit)
    }

    /// Runs `body` with a server that answers every request for an introspection with `status`
    /// and `json`, or not at all if there is no `json`. `requests` counts them.
    private static func withIssuer(
        answering status: HTTPResponse.Status,
        _ json: String?,
        requests: HTTPTransportBox<Int> = HTTPTransportBox(0),
        _ body: (_ issuer: URL) async throws -> Void
    ) async throws {
        let issuer = HTTPSSETransport(host: "127.0.0.1", port: 0)
        issuer.addRoute(.post, "/introspect", handler: { _ in
            requests.modify { $0 += 1 }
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

    /// Introspects the token `times` times at once, `later` seconds from now, and returns the
    /// warnings about the issuer. Other tests log at the same time.
    private static func warnings(
        introspecting times: Int = 1, with configuration: OAuthConfiguration, later: TimeInterval = 0
    ) async throws -> [String] {
        let endpoint = try #require(configuration.introspectionEndpoint)
        let now = ProcessInfo.processInfo.systemUptime + later
        return await TestLogRecording.record {
            await withTaskGroup(of: Void.self) { group in
                for _ in 1...times {
                    group.addTask {
                        #expect(await !configuration.introspect(token, at: endpoint, now: now).isValid)
                    }
                }
            }
        }.filter {
            $0.hasPrefix("warning com.cocoanetics.SwiftMCP.OAuth: ")
                && $0.contains(" \(configuration.issuer.absoluteString) failed: ")
        }
    }

    @Test("A wrong secret is logged once a minute, for however many requests")
    func wrongSecret() async throws {
        try await Self.withIssuer(answering: .unauthorized, #"{"error":"invalid_client"}"#) { issuer in
            let configuration = Self.configuration(issuer: issuer)
            let first = try await Self.warnings(introspecting: 20, with: configuration)
            #expect(first.count == 1)
            #expect(first.first?.contains(
                #"failed: HTTP 401, error "invalid_client". Check clientID and clientSecret "#) == true)

            #expect(try await Self.warnings(with: configuration, later: 30) == [])
            #expect(try await Self.warnings(introspecting: 20, with: configuration, later: 61).count == 1)
            #expect(try await Self.warnings(with: configuration, later: 90) == [])
        }
    }

    @Test("An empty secret, such as from a variable that is not set, does not hide the reason")
    func emptySecret() async throws {
        try await Self.withIssuer(answering: .unauthorized, #"{"error":"invalid_client"}"#) { issuer in
            let warnings = try await Self.warnings(with: Self.configuration(issuer: issuer, clientSecret: ""))
            #expect(warnings.first?.contains(#"failed: HTTP 401, error "invalid_client". "#) == true)
        }
    }

    @Test("Neither the token nor the secret is in the warning, however the issuer repeats them")
    func repeatedSecrets() async throws {
        let basic = "\(Self.clientID.formURLEncoded):\(Self.clientSecret.formURLEncoded)"
        let plain = [Self.token, Self.clientSecret, basic]
        let base64 = plain.map { Data($0.utf8).base64EncodedString() }
        let forms = plain + base64 + (plain + base64).map(\.formURLEncoded) + base64.map {
            $0.replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }

        for form in forms {
            // Without the line break, which the log leaves out, the second one is whole again.
            for repeated in [form, "\(form.prefix(3))\n\(form.dropFirst(3))"] {
                let json = try JSONEncoder().encode(["error": "bad \(repeated)!", "error_description": repeated])
                try await Self.withIssuer(answering: .unauthorized, String(bytes: json, encoding: .utf8)) { issuer in
                    let warnings = try await Self.warnings(with: Self.configuration(issuer: issuer))
                    #expect(warnings.count == 1)
                    #expect(warnings.first?.contains("failed: HTTP 401. Check clientID ") == true, "\(form)")
                }
            }
        }
    }

    @Test("The issuer's error value is shortened, and does not begin a new line")
    func unusualError() async throws {
        let error = "first\r\nsecond\u{1B}[31m\u{2028}" + String(repeating: "x", count: 1_000)
        let json = try JSONEncoder().encode(["error": error])
        try await Self.withIssuer(answering: .badRequest, String(bytes: json, encoding: .utf8)) { issuer in
            let logged = "firstsecond[31m" + String(repeating: "x", count: 85)
            let warnings = try await Self.warnings(with: Self.configuration(issuer: issuer))
            #expect(warnings.first?.contains("failed: HTTP 400, error \"\(logged)\". This is logged ") == true)
        }
    }

    @Test("An issuer that gives no usable answer is logged as well")
    func noUsableAnswer() async throws {
        try await Self.withIssuer(answering: .ok, #"{"scope":"mcp"}"#) { issuer in
            let warnings = try await Self.warnings(with: Self.configuration(issuer: issuer))
            #expect(warnings.first?.contains(#"failed: HTTP 200 without "active". "#) == true)
        }
        try await Self.withIssuer(answering: .ok, nil) { issuer in
            let configuration = Self.configuration(issuer: issuer, validationTimeLimit: 0.2)
            let warnings = try await Self.warnings(with: configuration)
            #expect(warnings.first?.contains("failed: no complete answer within 0.2 seconds. ") == true)
        }
        // Nothing listens on this port.
        let configuration = Self.configuration(issuer: try #require(URL(string: "http://127.0.0.1:9")))
        let warnings = try await Self.warnings(with: configuration)
        #expect(warnings.first?.contains("failed: no answer (URLError -") == true)
    }

    @Test("An issuer that refuses the token itself is not logged", arguments: [
        #"{"active":false}"#, #"{"active":true,"scope":"other"}"#
    ])
    func refusedToken(answer: String) async throws {
        try await Self.withIssuer(answering: .ok, answer) { issuer in
            let warnings = try await Self.warnings(
                with: Self.configuration(issuer: issuer, requiredScopes: ["mcp"]))
            #expect(warnings == [])
        }
    }

    @Test("A client that hangs up during the check is not logged")
    func clientHangsUp() async throws {
        let requests = HTTPTransportBox(0)
        try await Self.withIssuer(answering: .ok, nil, requests: requests) { issuer in
            let check = Task { try await Self.warnings(with: Self.configuration(issuer: issuer)) }
            #expect(await HTTPTransportTestHelpers.waitForCondition { requests.value == 1 })
            check.cancel()
            let warnings = try await check.value
            #expect(warnings == [])
        }
    }
}
#endif
