//
//  SecretsInLogTests.swift
//  SwiftMCP
//
//  Signs in through the OAuth proxy, opens sessions and calls a tool with every logger at
//  `trace`, and then looks for the secrets of these exchanges in the log.
//

#if Server && Client
import HTTPTypes
import SwiftCross
import Testing
@testable import SwiftMCP

@Suite("Secrets in the log", .tags(.unit), .loopbackShared, .timeLimit(.minutes(1)))
struct SecretsInLogTests {
    /// Marks every secret of this test that is not a token. Other tests log at the same time.
    private let mark = UUID().uuidString.filter { $0 != "-" }

    /// A value that lets whoever knows it act as the client.
    private func secret(_ name: String) -> String { "\(name).\(mark)" }

    /// What the client sends as its password with HTTP Basic.
    private var basicCredentials: String { Data("client:\(secret("client"))".utf8).base64EncodedString() }

    /// The two numbers that the tool adds. No other test has their sum in the log.
    private let numbers = (Int.random(in: 1_000_000_000...2_000_000_000), Int.random(in: 1_000_000...2_000_000))

    @Test("A sign-in, sessions and a tool call leave no secret in the log, but enough to find their lines")
    func signInSessionsAndToolCall() async throws {
        let issuer = try SilentIssuer(
            clientSecret: secret("client"), ticket: secret("ticket"), email: "\(mark)@example.com")
        defer { issuer.stop() }
        var signedIn = "", called = "", legacy: String?
        var sessions: Set<String> = []

        let log = try await TestLogRecording.record {
            try await withServer(issuer: issuer) { server, transport in
                signedIn = try await signIn(at: server, issuer: issuer)
                func call(_ endpoint: String, _ era: MCPClientEraPreference) async throws -> String? {
                    try await callTool(at: server, endpoint, era: era, token: issuer.tokens.access) {
                        sessions.formUnion(await transport.sessionManager.sessionIDs.map(\.uuidString))
                    }
                }
                let modern = try await call("/mcp", .modern)
                #expect(modern == nil)
                called = try #require(try await call("/mcp", .legacy))
                #if !canImport(FoundationNetworking)
                // As in HTTPTransportLegacySSETests.
                let sseSession: String = try #require(try await call("/sse", .legacy))
                legacy = sseSession
                #endif
            }
        }

        // The secrets were used.
        let codeRequest = try #require(issuer.requests(at: "/token authorization_code").first)
        #expect(codeRequest.headers["authorization"] == "Basic \(basicCredentials)")
        let form = try #require(String(bytes: codeRequest.body, encoding: .utf8))
        for name in ["code", "verifier", "client"] {
            #expect(form.contains(secret(name)))
        }
        #expect(issuer.requests(at: "/token refresh_token").count == 1)
        #expect(issuer.requests(at: "/register").count == 1)
        #expect(issuer.requests(at: "/jwks").count >= 1)
        sessions.formUnion([signedIn, called, legacy].compactMap(\.self))
        #expect(sessions.allSatisfy { UUID(uuidString: $0) != nil })

        // None of them is in the log. A token that is there in full has its signature there too.
        let signatures = issuer.tokens.all.compactMap { $0.split(separator: ".").last.map(String.init) }
        #expect(Set(signatures).count == 4)
        let secrets = ([mark, basicCredentials] + signatures + sessions).map { $0.lowercased() }
        let leaks = log.filter { line in
            let line = line.lowercased()
            return secrets.contains { line.contains($0) }
        }
        #expect(leaks == [])

        // The exchanges are, and each session can be followed.
        for (label, texts) in shownLines(signedIn: signedIn, called: called, legacy: legacy) {
            #expect(log.contains { line in
                line.contains(" com.cocoanetics.SwiftMCP.\(label): ")
                    && texts.allSatisfy { line.range(of: $0, options: .caseInsensitive) != nil }
            }, "\(label) has no line with \(texts)")
        }
    }

    /// The label of a logger and what one of its lines contains.
    private func shownLines(signedIn: String, called: String, legacy: String?) -> [(label: String, texts: [String])] {
        var lines: [(label: String, texts: [String])] = [
            ("HTTP", ["GET /authorize?<redacted> HTTP/1.1"]),
            ("HTTP", ["GET /u/login?<redacted> HTTP/1.1"]),
            ("HTTP", ["POST /oauth/register HTTP/1.1", " bytes of an OAuth message left out]"]),
            ("HTTP", ["POST /oauth/token HTTP/1.1", " bytes of an OAuth message left out]"]),
            ("HTTP", ["HTTP/1.1 200 OK", "Mcp-Session-Id: \(signedIn.prefix(8))\n", " of an OAuth message left out]"]),
            ("HTTP", [
                "POST /mcp?<redacted> HTTP/1.1", "Mcp-Session-Id: \(called.prefix(8))\n", "Cookie: <redacted>",
                "X-API-Key: <redacted>", "X-Badge: <redacted>", #""accessToken":"<redacted>""#
            ]),
            ("SSE", ["Connection Established"]),
            ("HTTPSSETransport", ["Stored validated access token in session \(signedIn.prefix(8))"]),
            ("HTTPSSETransport", ["/u/login?<redacted>"]),
            ("SessionManager", ["connect session=\(called.prefix(8)) "]),
            ("MCPServerProxy", ["Connected to MCP server: "])
        ]
        if let legacy {
            lines += [
                ("HTTP", ["POST /messages/\(legacy.prefix(8)) HTTP/1.1"]),
                ("SSE", ["event: endpoint", "/messages/\(legacy.prefix(8))\n"]),
                ("SessionManager", ["connect session=\(legacy.prefix(8)) "]),
                ("MCPServerProxy", ["Received JSON-RPC message: ", "\(numbers.0 + numbers.1)"])
            ]
        }
        return lines
    }

    // MARK: - Exchanges

    /// Runs `body` with a server whose OAuth proxy forwards to `issuer`.
    private func withServer(
        issuer: SilentIssuer, _ body: (_ url: URL, _ transport: HTTPSSETransport) async throws -> Void
    ) async throws {
        let server = HTTPSSETransport(server: Calculator(), host: "127.0.0.1", port: 0)
        server.oauthConfiguration = issuer.configuration
        server.redactedLogHeaders = [HTTPField.Name("X-Badge")!]
        try await server.start()
        do {
            try await body(URL(string: "http://127.0.0.1:\(server.port)")!, server)
        } catch {
            try? await server.stop()
            throw error
        }
        try await server.stop()
    }

    /// Takes the steps of a sign-in that pass through the server. Returns the session it opened.
    private func signIn(at server: URL, issuer: SilentIssuer) async throws -> String {
        let browser = URLSession(configuration: .ephemeral, delegate: NoRedirectDelegate(), delegateQueue: nil)
        defer { browser.finishTasksAndInvalidate() }
        func send(
            _ method: String, _ target: String, body: String? = nil, headers: [String: String] = [:]
        ) async throws -> HTTPURLResponse {
            var request = URLRequest(url: URL(string: server.absoluteString + target)!)
            request.httpMethod = method
            request.httpBody = body.map { Data($0.utf8) }
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            request.setValue("https://client.example/start?state=\(secret("state"))", forHTTPHeaderField: "Referer")
            request.setValue(secret("key"), forHTTPHeaderField: "X-API-Key")
            request.setValue(secret("badge"), forHTTPHeaderField: "X-Badge")
            for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
            return try #require(try await browser.data(for: request).1 as? HTTPURLResponse)
        }

        #expect(try await send("GET", "/.well-known/oauth-authorization-server").statusCode == 200)
        let registration = try await send(
            "POST", "/oauth/register", body: #"{"application_type":"web"}"#,
            headers: ["Content-Type": "application/json"])
        #expect(registration.statusCode == 201)

        let query = "client_id=client&state=\(secret("state"))&code_challenge=\(secret("challenge"))"
        for target in ["/authorize?\(query)", "/u/login?\(query)", "/oauth/resume?\(query)"] {
            #expect(try await send("GET", target).statusCode == 302, "\(target)")
        }

        let token = try await send("POST", "/oauth/token", body: [
            "grant_type=authorization_code", "code=\(secret("code"))", "code_verifier=\(secret("verifier"))",
            "client_id=client", "client_secret=\(secret("client"))"
        ].joined(separator: "&"), headers: ["Authorization": "Basic \(basicCredentials)"])
        #expect(token.statusCode == 200)
        let session = try #require(token.value(forHTTPHeaderField: "Mcp-Session-Id"))

        let refresh = try await send(
            "POST", "/oauth/token", body: "grant_type=refresh_token&refresh_token=\(issuer.tokens.refresh)",
            headers: ["Authorization": "Basic \(basicCredentials)", "Mcp-Session-Id": session])
        #expect(refresh.value(forHTTPHeaderField: "Mcp-Session-Id") == session)
        let userInfo = try await send(
            "GET", "/userinfo", headers: ["Authorization": "Bearer \(issuer.tokens.refreshed)"])
        #expect(userInfo.statusCode == 200)
        return session
    }

    /// Calls a tool through `endpoint`, and `whileConnected` after it. Returns the session, if
    /// there are sessions in the protocol's `era`.
    private func callTool(
        at server: URL, _ endpoint: String, era: MCPClientEraPreference, token: String,
        whileConnected: () async -> Void
    ) async throws -> String? {
        let proxy = MCPServerProxy(config: .sse(config: MCPServerSseConfig(
            url: URL(string: "\(server.absoluteString)\(endpoint)?key=\(secret("key"))")!,
            headers: [
                "Cookie": "login=\(secret("cookie"))", "X-API-Key": secret("key"), "X-Badge": secret("badge")
            ])))
        await proxy.setEraPreference(era)
        await proxy.setMeta(["accessToken": .string(token)])
        try await proxy.connect()
        let sum = try await proxy.callTool("add", arguments: ["a": .integer(numbers.0), "b": .integer(numbers.1)])
        #expect(sum == "\(numbers.0 + numbers.1)")
        await whileConnected()
        let session = endpoint == "/sse" ? await proxy.endpointURL?.lastPathComponent : await proxy.sessionID
        await proxy.disconnect()
        return session
    }
}
#endif
