//
//  SecretsInLogLinesTests.swift
//  SwiftMCP
//
//  Single log lines that would show a secret if they quoted all they are about.
//

#if Server && Client
import HTTPTypes
import Logging
import SwiftCross
import Testing
@testable import SwiftMCP

@Suite("Secrets in single log lines", .tags(.unit), .loopbackShared, .timeLimit(.minutes(1)))
struct SecretsInLogLinesTests {
    /// The secret of a test. Other tests log at the same time.
    private let mark = UUID().uuidString.filter { $0 != "-" }

    /// No recording gets the lines of a logger that a test made before this.
    init() {
        TestLoggingBootstrap.install()
    }

    @Test("A route that fails with a URLError does not log the query of its URL")
    func failingRoute() async throws {
        let host = "\(UUID().uuidString.lowercased()).example"
        let url = try #require(URL(string: "https://user:\(mark)@\(host)/keys?key=\(mark)"))
        let transport = HTTPSSETransport(server: Calculator(), host: "127.0.0.1", port: 0)
        transport.addRoute(.get, "/failing", handler: { _ -> HTTPRouteResponse<Data?> in
            throw URLError(.timedOut, userInfo: [NSURLErrorFailingURLErrorKey: url])
        })

        let log = await TestLogRecording.record {
            let request = HTTPRequest(method: .get, scheme: "http", authority: "localhost", path: "/failing")
            let response = await transport.handle(head: request, bodyStream: AsyncStream { $0.finish() })
            #expect(response.status == .internalServerError)
        }

        #expect(log.contains {
            $0.contains("Route handler error: ") && $0.contains("(URLError -1001, https://\(host)/keys?<redacted>)")
        })
        #expect(!log.contains { $0.contains(mark) })
    }

    @Test("A server's answer that it no longer knows the session is logged without the session ID")
    func answerWithSessionID() async throws {
        let session = "\(mark)-session"
        let receiver = try LocalWebhookReceiver(responseBody: { request in
            request.headers["mcp-session-id"] == nil
                ? Data(#"{"jsonrpc":"2.0","id":1,"result":{}}"#.utf8)
                : Data("No session \(session.lowercased()) here".utf8)
        }, handler: { number, _ in
            number == 1
                ? (200, ["Content-Type": "application/json", "Mcp-Session-Id": session])
                : (404, ["Content-Type": "text/plain"])
        })
        defer { receiver.stop() }
        let url = try #require(URL(string: "http://127.0.0.1:\(receiver.port)\(receiver.path)"))
        let config = MCPServerSseConfig(url: url)

        let log = try await TestLogRecording.record {
            let proxy = MCPServerProxy(config: .sse(config: config))
            let connection = MCPProxyHTTPSession(configuration: .ephemeral)
            defer { connection.retire() }
            func send() async throws {
                _ = try await proxy.streamableRequestResponse(
                    session: connection, endpointURL: url, sseConfig: config, requestID: .integer(1),
                    requestBody: Data("{}".utf8), lastEventID: nil, retryMilliseconds: 0)
            }
            try await send()
            #expect(await proxy.sessionID == session)
            await #expect { try await send() } throws: {
                guard case MCPServerProxyError.sessionInvalidated = $0 else { return false }
                return true
            }
        }

        #expect(log.contains { $0.contains("session invalidated by server: No session \(mark.prefix(8)) here") })
        #expect(!log.contains { $0.range(of: mark, options: .caseInsensitive) != nil })
    }

    #if !canImport(FoundationNetworking)
    @Test("A client that cannot reach its server does not log the query of the server's URL")
    func unreachableServer() async throws {
        let log = try await TestLogRecording.record {
            let url = try #require(URL(string: "http://127.0.0.1:9/sse?key=\(mark)"))
            let proxy = MCPServerProxy(config: .sse(config: MCPServerSseConfig(url: url)))
            await #expect(throws: (any Error).self) { try await proxy.connect() }
            await proxy.disconnect()
        }
        #expect(log.contains { $0.contains("SSE stream error: ") })
        #expect(!log.contains { $0.contains(mark) })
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
