//
//  SecretsInLogTests.swift
//  SwiftMCP
//
//  Signs in through the OAuth proxy, opens sessions and calls a tool with every logger at
//  `trace`, and then looks for the secrets of these exchanges in the log.
//

#if Server && Client
import HTTPTypes
import Logging
import SwiftCross
import Testing
@testable import SwiftMCP

@Suite("Secrets in the log", .tags(.unit), .loopbackShared, .timeLimit(.minutes(1)))
struct SecretsInLogTests {
    /// Marks every secret of this test. Other tests log at the same time.
    private let mark = UUID().uuidString.filter { $0 != "-" }

    /// A value that lets whoever knows it act as the client.
    private func secret(_ name: String) -> String { "\(name).\(mark)" }

    /// The lines of `log` that contain one of `secrets`.
    private func leaks(of secrets: [String], in log: [String]) -> [String] {
        log.filter { line in secrets.contains { line.range(of: $0, options: .caseInsensitive) != nil } }
    }

    @Test("A sign-in, sessions and a tool call leave no secret in the log, but enough to find their lines")
    func signInSessionsAndToolCall() async throws {
        var sessions: [String] = []
        let log = try await TestLogRecording.record {
            try await withServer { server in
                sessions.append(try await signIn(at: server))
                #expect(try await callTool(at: server, era: .modern) == nil)
                sessions.append(try #require(try await callTool(at: server, era: .legacy)))
                #if !canImport(FoundationNetworking)
                // As in HTTPTransportLegacySSETests.
                sessions.append(try await pingLegacyEndpoint(at: server))
                #endif
            }
        }

        #expect(sessions.allSatisfy { UUID(uuidString: $0) != nil })
        #expect(leaks(of: sessions + [mark], in: log) == [])

        // The exchanges are in the log, and each session can be followed.
        let shown = [
            "/authorize?<redacted>", "/oauth/resume", "/oauth/token", "/userinfo",
            "Cookie: <redacted>", "X-Badge: <redacted>", #""accessToken":"<redacted>""#,
            "Stored validated access token in session \(sessions[0].prefix(8))"
        ] + sessions.dropFirst().map { "connect session=\($0.prefix(8)) " }
        for text in shown {
            #expect(log.contains { $0.range(of: text, options: .caseInsensitive) != nil }, "\(text) is missing")
        }
    }

    // MARK: - Exchanges

    /// Runs `body` with a server whose OAuth proxy forwards to a local authorization server.
    /// That one runs in this process too, so its side of the exchanges is logged as well.
    private func withServer(_ body: (_ url: URL) async throws -> Void) async throws {
        let issuer = makeIssuer()
        let server = HTTPSSETransport(server: Calculator(), host: "127.0.0.1", port: 0)
        do {
            try await issuer.start()
            let issuerURL = URL(string: "http://127.0.0.1:\(issuer.port)")!
            let accessToken = secret("access")
            server.oauthConfiguration = OAuthConfiguration(
                issuer: issuerURL,
                authorizationEndpoint: issuerURL.appendingPathComponent("authorize"),
                tokenEndpoint: issuerURL.appendingPathComponent("oauth/token"),
                transparentProxy: true,
                tokenValidator: { $0 == accessToken })
            server.redactedLogHeaders = [HTTPField.Name("X-Badge")!]
            try await server.start()
            try await body(URL(string: "http://127.0.0.1:\(server.port)")!)
            try await server.stop()
            try await issuer.stop()
        } catch {
            try? await server.stop()
            try? await issuer.stop()
            throw error
        }
    }

    private func makeIssuer() -> HTTPSSETransport {
        let tokens = [
            "access_token": secret("access"), "refresh_token": secret("refresh"), "id_token": secret("identity"),
            "token_type": "Bearer"
        ]
        let redirect = "/login?ticket=\(secret("ticket"))"
        let userInfo = ["sub": "alice", "email": "\(mark)@example.com"]
        let json: HTTPFields = [.contentType: "application/json"]

        let issuer = HTTPSSETransport(host: "127.0.0.1", port: 0)
        issuer.addRoute(.post, "/oauth/token", handler: { _ in
            HTTPRouteResponse<Data?>(status: .ok, headerFields: json, body: try JSONEncoder().encode(tokens))
        })
        issuer.addRoute(.get, "/oauth/*", handler: { _ in
            HTTPRouteResponse<Data?>(status: .found, headerFields: [.location: redirect], body: nil)
        })
        issuer.addRoute(.get, "/userinfo", handler: { _ in
            HTTPRouteResponse<Data?>(status: .ok, headerFields: json, body: try JSONEncoder().encode(userInfo))
        })
        return issuer
    }

    /// Takes the steps of a sign-in that pass through the server. Returns the session it opened.
    private func signIn(at server: URL) async throws -> String {
        let browser = URLSession(configuration: .ephemeral, delegate: NoRedirectDelegate(), delegateQueue: nil)
        defer { browser.finishTasksAndInvalidate() }
        func send(_ method: String, _ target: String, body: String? = nil) async throws -> HTTPURLResponse {
            var request = URLRequest(url: URL(string: server.absoluteString + target)!)
            request.httpMethod = method
            request.httpBody = body.map { Data($0.utf8) }
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            request.setValue("Bearer \(secret("access"))", forHTTPHeaderField: "Authorization")
            request.setValue("https://client.example/start?state=\(secret("state"))", forHTTPHeaderField: "Referer")
            return try #require(try await browser.data(for: request).1 as? HTTPURLResponse)
        }

        let authorize = try await send(
            "GET", "/authorize?client_id=client&state=\(secret("state"))&code_challenge=\(secret("challenge"))")
        #expect(authorize.statusCode == 302)
        let resume = try await send("GET", "/oauth/resume?state=\(secret("state"))")
        #expect(resume.statusCode == 302)
        let token = try await send("POST", "/oauth/token", body: [
            "grant_type=authorization_code", "code=\(secret("code"))", "code_verifier=\(secret("verifier"))",
            "client_id=client", "client_secret=\(secret("client"))"
        ].joined(separator: "&"))
        #expect(token.statusCode == 200)
        #expect(try await send("GET", "/userinfo").statusCode == 200)
        return try #require(token.value(forHTTPHeaderField: "Mcp-Session-Id"))
    }

    /// Calls a tool. Returns the session, if there are sessions in the protocol's `era`.
    private func callTool(at server: URL, era: MCPClientEraPreference) async throws -> String? {
        let proxy = MCPServerProxy(config: .sse(config: MCPServerSseConfig(
            url: URL(string: "\(server.absoluteString)/mcp?key=\(secret("key"))")!,
            headers: [
                "Cookie": "login=\(secret("cookie"))", "X-API-Key": secret("key"), "X-Badge": secret("badge")
            ])))
        await proxy.setEraPreference(era)
        await proxy.setMeta(["accessToken": .string(secret("access"))])
        try await proxy.connect()
        #expect(try await proxy.callTool("add", arguments: ["a": 1, "b": 2]) == "3")
        let session = await proxy.sessionID
        await proxy.disconnect()
        return session
    }

    /// Pings the server through the endpoints of the legacy transport. Returns the session.
    private func pingLegacyEndpoint(at server: URL) async throws -> String {
        let proxy = MCPServerProxy(config: .sse(config: MCPServerSseConfig(
            url: URL(string: "\(server.absoluteString)/sse?key=\(secret("key"))")!)))
        await proxy.setMeta(["accessToken": .string(secret("access"))])
        try await proxy.connect()
        try await proxy.ping()
        let session = await proxy.endpointURL?.lastPathComponent
        await proxy.disconnect()
        return try #require(session)
    }

    // MARK: - Single lines

    #if !canImport(FoundationNetworking)
    @Test("A client that cannot reach its server does not log the query of the server's URL")
    func unreachableServer() async throws {
        let log = try await TestLogRecording.record {
            let url = try #require(URL(string: "http://127.0.0.1:9/sse?key=\(secret("key"))"))
            let proxy = MCPServerProxy(config: .sse(config: MCPServerSseConfig(url: url)))
            await #expect(throws: (any Error).self) { try await proxy.connect() }
            await proxy.disconnect()
        }
        #expect(log.contains { $0.contains("SSE stream error: ") })
        #expect(leaks(of: [mark], in: log) == [])
    }
    #endif

    @Test("A message that arrives on a line is logged without the access token in it")
    func lineTransport() async {
        let message = #"""
            {"jsonrpc":"2.0","id":"\#(mark)","method":"ping","params":{"_meta":{"accessToken":"secret"}}}
            """#
        let log = await TestLogRecording.record {
            let route = LineDispatch.Route(
                dispatcher: nil, server: Calculator(), logger: Logger(label: mark), label: "Line", reply: { _ in })
            await LineDispatch.handle(message, session: Session(id: UUID()), route: route)
        }
        #expect(log.filter { $0.contains("trace \(mark): ") } == ["""
            trace \(mark): Line IN:

            {"jsonrpc":"2.0","id":"\(mark)","method":"ping","params":{"_meta":{"accessToken":"<redacted>"}}} [:]
            """])
    }
}
#endif
