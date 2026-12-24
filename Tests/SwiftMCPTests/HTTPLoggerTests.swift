//
//  HTTPLoggerTests.swift
//  SwiftMCP
//
//  What a connection's HTTP log contains at which level: bodies are only read when
//  they are logged, and credentials are never written.
//

#if Server
import HTTPTypes
import Logging
import NIOCore
import NIOEmbedded
import NIOHTTP1
import Testing
@testable import SwiftMCP

@Suite("HTTP log", .tags(.unit))
struct HTTPLoggerTests {
    @Test("At info no body is copied, and only the start of an SSE stream is logged")
    func infoLevel() throws {
        let connection = LoggedConnection(level: .info)
        defer { connection.close() }
        let megabyte = String(repeating: "x", count: 1 << 20)

        try connection.receive(.POST, "/mcp", body: [megabyte, megabyte])
        try connection.send(body: [megabyte, megabyte])
        try connection.receive(.GET, "/mcp")
        try connection.send(headers: ["Content-Type": "text/event-stream"], body: ["data: 1\n\n", "data: 2\n\n"])
        connection.close()

        #expect(connection.copies.value == 0)
        #expect(connection.log == [
            LogLine(.info, "Connection Established:\nHTTP/1.1 200 OK\nContent-Type: text/event-stream\n\n")
        ])
    }

    @Test("At trace whole messages are logged, and an SSE stream message by message")
    func traceLevel() throws {
        let connection = LoggedConnection(level: .trace)
        defer { connection.close() }

        try connection.receive(.POST, "/mcp", headers: ["Host": "localhost"], body: ["{\"id\":", "1}"])
        try connection.send(headers: ["Content-Type": "application/json"], body: ["{\"result\":", "{}}"])
        try connection.receive(.GET, "/sse")
        try connection.send(headers: ["Content-Type": "text/event-stream"], body: ["data: 1\n\n", "data: 2\n\n"])

        #expect(connection.log == [
            LogLine(.trace, "POST /mcp HTTP/1.1\nHost: localhost\n\n{\"id\":1}\n"),
            LogLine(.trace, "HTTP/1.1 200 OK\nContent-Type: application/json\n\n{\"result\":{}}\n"),
            LogLine(.trace, "GET /sse HTTP/1.1\n\n"),
            LogLine(.info, "Connection Established:\nHTTP/1.1 200 OK\nContent-Type: text/event-stream\n\n"),
            LogLine(.trace, "SSE: data: 1\n\n"),
            LogLine(.trace, "SSE: data: 2\n\n")
        ])
    }

    @Test("Of a credential or session header only the name is logged", arguments: [Logger.Level.info, .trace])
    func credentials(level: Logger.Level) throws {
        let connection = LoggedConnection(level: level)
        defer { connection.close() }
        let request: HTTPHeaders = [
            "authorization": "Bearer secret", "Proxy-Authorization": "Basic secret", "Cookie": "login=secret",
            "Mcp-Session-Id": "secret", "Accept": "text/event-stream"
        ]
        let response: HTTPHeaders = [
            "Set-Cookie": "login=secret", "SET-COOKIE": "theme=secret", "mcp-session-id": "secret",
            "Content-Type": "text/event-stream"
        ]

        try connection.receive(.POST, "/mcp", headers: request)
        try connection.send(headers: response)
        try connection.receive(.GET, "/mcp", headers: request)
        try connection.send(headers: response)

        let requestLines = """
            authorization: <redacted>
            Proxy-Authorization: <redacted>
            Cookie: <redacted>
            Mcp-Session-Id: <redacted>
            Accept: text/event-stream


            """
        let responseLines = """
            HTTP/1.1 200 OK
            Set-Cookie: <redacted>
            SET-COOKIE: <redacted>
            mcp-session-id: <redacted>
            Content-Type: text/event-stream


            """
        #expect(connection.log == [
            LogLine(.trace, "POST /mcp HTTP/1.1\n" + requestLines),
            LogLine(.trace, responseLines),
            LogLine(.trace, "GET /mcp HTTP/1.1\n" + requestLines),
            LogLine(.info, "Connection Established:\n" + responseLines)
        ].filter { $0.level >= level })
    }

    @Test("A level raised inside a body is in force from there on")
    func levelRaisedInsideBody() throws {
        let connection = LoggedConnection(level: .info)
        defer { connection.close() }

        try connection.receive(.head(.init(version: .http1_1, method: .POST, uri: "/first")))
        try connection.receive(.body(ByteBuffer(string: "missed ")))
        connection.level.value = .trace
        try connection.receive(.body(ByteBuffer(string: "logged")))
        try connection.receive(.end(nil))

        connection.level.value = .info
        try connection.send(.head(.init(version: .http1_1, status: .ok)))
        try connection.send(.body(.byteBuffer(ByteBuffer(string: "missed"))))
        connection.level.value = .trace
        try connection.send(.end(nil))

        try connection.receive(.POST, "/second", body: ["whole"])
        try connection.send(body: ["whole"])

        #expect(connection.log == [
            LogLine(.trace, "POST /first HTTP/1.1\n\n[7 bytes passed while trace was off]\nlogged\n"),
            LogLine(.trace, "HTTP/1.1 200 OK\n\n[6 bytes passed while trace was off]\n"),
            LogLine(.trace, "POST /second HTTP/1.1\n\nwhole\n"),
            LogLine(.trace, "HTTP/1.1 200 OK\n\nwhole\n")
        ])
    }

    @Test("A message during which trace is switched off is dropped, and leaves nothing for the next")
    func levelLoweredInsideBody() throws {
        let connection = LoggedConnection(level: .trace)
        defer { connection.close() }

        try connection.receive(.head(.init(version: .http1_1, method: .POST, uri: "/first")))
        try connection.receive(.body(ByteBuffer(string: "first")))
        connection.level.value = .info
        try connection.receive(.end(nil))
        connection.level.value = .trace
        try connection.receive(.POST, "/second", body: ["second"])

        #expect(connection.log == [LogLine(.trace, "POST /second HTTP/1.1\n\nsecond\n")])
    }

    @Test("Raising the level logs an open SSE stream from its next message on")
    func levelRaisedInsideStream() throws {
        let connection = LoggedConnection(level: .notice)
        defer { connection.close() }

        try connection.receive(.GET, "/mcp")
        let headers: HTTPHeaders = ["Content-Type": "text/event-stream"]
        try connection.send(.head(.init(version: .http1_1, status: .ok, headers: headers)))
        try connection.send(.body(.byteBuffer(ByteBuffer(string: "data: 1\n\n"))))
        connection.level.value = .trace
        try connection.send(.body(.byteBuffer(ByteBuffer(string: "data: 2\n\n"))))

        #expect(connection.log == [LogLine(.trace, "SSE: data: 2\n\n")])
        #expect(connection.copies.value == 1)
    }

    @Test("Only a stream that was opened is logged as one, not the other responses of its connection")
    func responsesBesidesStreams() throws {
        let connection = LoggedConnection(level: .trace)
        defer { connection.close() }

        try connection.receive(.GET, "/mcp")
        try connection.send(status: .methodNotAllowed, body: ["No stream here"])
        try connection.receive(.POST, "/mcp", body: ["{}"])
        try connection.send(body: ["[]"])
        try connection.receive(.GET, "/mcp")
        try connection.send(headers: ["Content-Type": "Text/Event-Stream; q=1"], body: ["data: 1\n\n"])
        try connection.receive(.POST, "/mcp", body: ["{}"])
        try connection.send(headers: ["Content-Type": "text/event-stream"], body: ["data: 2\n\n", "data: 3\n\n"])

        #expect(connection.log == [
            LogLine(.trace, "GET /mcp HTTP/1.1\n\n"),
            LogLine(.trace, "HTTP/1.1 405 Method Not Allowed\n\nNo stream here\n"),
            LogLine(.trace, "POST /mcp HTTP/1.1\n\n{}\n"),
            LogLine(.trace, "HTTP/1.1 200 OK\n\n[]\n"),
            LogLine(.trace, "GET /mcp HTTP/1.1\n\n"),
            LogLine(.info, "Connection Established:\nHTTP/1.1 200 OK\nContent-Type: Text/Event-Stream; q=1\n\n"),
            LogLine(.trace, "SSE: data: 1\n\n"),
            LogLine(.trace, "POST /mcp HTTP/1.1\n\n{}\n"),
            LogLine(.trace, "HTTP/1.1 200 OK\nContent-Type: text/event-stream\n\ndata: 2\n\ndata: 3\n\n\n")
        ])
    }

    @Test("A character that is split between two parts of a body is logged whole")
    func splitCharacters() throws {
        let connection = LoggedConnection(level: .trace)
        defer { connection.close() }
        let text = "Grüße für 5 €"

        try connection.receive(.head(.init(version: .http1_1, method: .POST, uri: "/mcp")))
        for byte in text.utf8 { try connection.receive(.body(ByteBuffer(bytes: [byte]))) }
        try connection.receive(.end(nil))
        try connection.send(.head(.init(version: .http1_1, status: .ok)))
        for byte in text.utf8 { try connection.send(.body(.byteBuffer(ByteBuffer(bytes: [byte])))) }
        try connection.send(.end(nil))

        #expect(connection.log == [
            LogLine(.trace, "POST /mcp HTTP/1.1\n\n\(text)\n"),
            LogLine(.trace, "HTTP/1.1 200 OK\n\n\(text)\n")
        ])
    }
}

@Suite("What the HTTP log leaves out", .tags(.unit))
struct HTTPLoggerRedactionTests {
    @Test("The value of an API key and of each header the server's owner named is left out")
    func namedHeaders() throws {
        let connection = LoggedConnection(level: .trace, redactedHeaders: [HTTPField.Name("X-Badge")!])
        defer { connection.close() }

        try connection.receive(.POST, "/mcp", headers: [
            "x-api-key": "secret", "Api-Key": "secret", "X-Auth-Token": "secret", "x-badge": "secret",
            "X-Request-ID": "7"
        ])
        try connection.send(headers: ["X-Badge": "secret"])

        #expect(connection.log == [
            LogLine(.trace, """
                POST /mcp HTTP/1.1
                x-api-key: <redacted>
                Api-Key: <redacted>
                X-Auth-Token: <redacted>
                x-badge: <redacted>
                X-Request-ID: 7


                """),
            LogLine(.trace, "HTTP/1.1 200 OK\nX-Badge: <redacted>\n\n")
        ])
    }

    @Test("A session ID is logged by its first eight characters, a URL without its query")
    func sessionsAndURLs() throws {
        let connection = LoggedConnection(level: .trace)
        defer { connection.close() }
        let session = "6F9619FF-8B86-D011-B42D-00C04FC964FF"

        try connection.receive(.GET, "/sse?key=secret")
        try connection.send(
            headers: ["Content-Type": "text/event-stream"],
            body: ["event: endpoint\ndata: http://localhost/messages/\(session)\n\n"])
        try connection.receive(.POST, "/messages/\(session)?key=secret", headers: [
            "Mcp-Session-Id": session, "Referer": "https://client.example/start?code=secret",
            "X-Original-URI": "/messages/\(session)?key=secret", "Accept": "*/*;q=0.1"
        ])
        try connection.send(status: .found, headers: [
            "mcp-session-id": session.lowercased(), "Location": "https://client.example/callback#access_token=secret"
        ])

        #expect(connection.log == [
            LogLine(.trace, "GET /sse?<redacted> HTTP/1.1\n\n"),
            LogLine(.info, "Connection Established:\nHTTP/1.1 200 OK\nContent-Type: text/event-stream\n\n"),
            LogLine(.trace, "SSE: event: endpoint\ndata: http://localhost/messages/6F9619FF\n\n"),
            LogLine(.trace, """
                POST /messages/6F9619FF?<redacted> HTTP/1.1
                Mcp-Session-Id: 6F9619FF
                Referer: https://client.example/start?<redacted>
                X-Original-URI: /messages/6F9619FF?<redacted>
                Accept: */*;q=0.1


                """),
            LogLine(.trace, """
                HTTP/1.1 302 Found
                mcp-session-id: 6F9619FF
                Location: https://client.example/callback#<redacted>


                """)
        ])
    }

    @Test("Of the bodies at the authorization server's endpoints only the size is logged", arguments: [
        "/oauth/token", "//oauth/register", "/authorize", "/userinfo", "/u/login"
    ])
    func oauthBodies(target: String) throws {
        let connection = LoggedConnection(level: .trace)
        defer { connection.close() }

        try connection.receive(.POST, target, body: ["client_secret=", "secret"])
        try connection.send(body: ["{\"access_token\":", "\"secret\"}"])
        try connection.receive(.POST, "/mcp", body: ["{}"])
        try connection.send(body: ["{}"])

        #expect(connection.log == [
            LogLine(.trace, "POST \(target) HTTP/1.1\n\n[20 bytes of an OAuth message left out]\n"),
            LogLine(.trace, "HTTP/1.1 200 OK\n\n[25 bytes of an OAuth message left out]\n"),
            LogLine(.trace, "POST /mcp HTTP/1.1\n\n{}\n"),
            LogLine(.trace, "HTTP/1.1 200 OK\n\n{}\n")
        ])
    }

    @Test("The access token that a message carries is left out, even if it arrives in two parts")
    func accessTokenInMessage() throws {
        let connection = LoggedConnection(level: .trace)
        defer { connection.close() }

        try connection.receive(.POST, "/mcp", body: [
            #"{"params":{"_meta":{"accessToken" : "sec\"#, #""ret\\","progressToken":"p"}},"id":2}"#
        ])

        #expect(connection.log == [
            LogLine(.trace, """
                POST /mcp HTTP/1.1

                {"params":{"_meta":{"accessToken" : "<redacted>","progressToken":"p"}},"id":2}

                """)
        ])
    }
}

private struct LogLine: Equatable {
    let level: Logger.Level
    let message: String

    init(_ level: Logger.Level, _ message: String) {
        self.level = level
        self.message = message
    }
}

/// A server connection as its ``HTTPLogger`` sees it, with a level that can change while it is open.
private final class LoggedConnection {
    let level: HTTPTransportBox<Logger.Level>
    /// How many parts of a body were copied for the log.
    let copies = HTTPTransportBox(0)
    private let lines = HTTPTransportBox<[LogLine]>([])
    private let channel: EmbeddedChannel

    var log: [LogLine] { lines.value }

    init(level initialLevel: Logger.Level, redactedHeaders: Set<HTTPField.Name> = []) {
        level = HTTPTransportBox(initialLevel)
        let handler = HTTPLogger(redactedHeaders: redactedHeaders, copyText: { [copies] buffer in
            copies.modify { $0 += 1 }
            return String(buffer: buffer)
        })
        let logger = Logger(label: "HTTP") { [level, lines] _ in
            AdjustableLogHandler(level: level, lines: lines)
        }
        handler.httpLogger = logger
        handler.sseLogger = logger
        channel = EmbeddedChannel(handler: handler)
    }

    func receive(_ part: HTTPServerRequestPart) throws { try channel.writeInbound(part) }
    func send(_ part: HTTPServerResponsePart) throws { try channel.writeOutbound(part) }

    func receive(_ method: HTTPMethod, _ uri: String, headers: HTTPHeaders = [:], body: [String] = []) throws {
        try receive(.head(.init(version: .http1_1, method: method, uri: uri, headers: headers)))
        for part in body { try receive(.body(ByteBuffer(string: part))) }
        try receive(.end(nil))
    }

    func send(status: HTTPResponseStatus = .ok, headers: HTTPHeaders = [:], body: [String] = []) throws {
        try send(.head(.init(version: .http1_1, status: status, headers: headers)))
        for part in body { try send(.body(.byteBuffer(ByteBuffer(string: part)))) }
        try send(.end(nil))
    }

    func close() {
        _ = try? channel.finish(acceptAlreadyClosed: true)
    }
}

/// Reads its level anew for each message, like the handler of a server whose log level
/// is changed while it runs.
private struct AdjustableLogHandler: LogHandler {
    let level: HTTPTransportBox<Logger.Level>
    let lines: HTTPTransportBox<[LogLine]>
    var metadata: Logger.Metadata = [:]

    var logLevel: Logger.Level {
        get { level.value }
        set { level.value = newValue }
    }

    subscript(metadataKey key: String) -> Logger.Metadata.Value? {
        get { metadata[key] }
        set { metadata[key] = newValue }
    }

    func log(event: LogEvent) {
        lines.modify { $0.append(LogLine(event.level, event.message.description)) }
    }
}
#endif
