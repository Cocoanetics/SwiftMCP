//
//  HTTPLoggerRedactionTests.swift
//  SwiftMCP
//
//  What a connection's HTTP log leaves out of the messages it shows: whatever would let a
//  reader of the log act as a client.
//

#if Server
import HTTPTypes
import Logging
import NIOCore
import NIOHTTP1
import Testing
@testable import SwiftMCP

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

    @Test("A header that is named while a connection is open is left out from the next message on")
    func headerNamedAtRunTime() throws {
        let connection = LoggedConnection(level: .trace)
        defer { connection.close() }
        let events: HTTPHeaders = ["Content-Type": "text/event-stream", "X-Badge": "secret"]

        try connection.receive(.GET, "/mcp", headers: ["X-Badge": "7"])
        connection.redactedHeaders.value = [HTTPField.Name("x-badge")!]
        try connection.send(headers: events)
        try connection.receive(.POST, "/mcp", headers: ["X-Badge": "secret"])

        #expect(connection.log == [
            LogLine(.trace, "GET /mcp HTTP/1.1\nX-Badge: 7\n\n"),
            LogLine(.info, """
                Connection Established:
                HTTP/1.1 200 OK
                Content-Type: text/event-stream
                X-Badge: <redacted>


                """),
            LogLine(.trace, "POST /mcp HTTP/1.1\nX-Badge: <redacted>\n\n")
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

    @Test("The query of a URL is left out of a header even if the URL does not look like one", arguments: [
        // A redirect to a native app (RFC 8252 §7.1), and one relative to the page.
        ("Location", "com.example.app:/callback?code=secret", "com.example.app:/callback?<redacted>"),
        ("Location", "login?state=secret", "login?<redacted>"), ("X-Next", "#token=secret", "#<redacted>")
    ])
    func unusualURL(header: String, value: String, logged: String) throws {
        let connection = LoggedConnection(level: .trace)
        defer { connection.close() }

        try connection.receive(.GET, "/authorize")
        try connection.send(status: .found, headers: [header: value])

        #expect(connection.log.last == LogLine(.trace, "HTTP/1.1 302 Found\n\(header): \(logged)\n\n"))
    }

    @Test("Of a header whose name is not valid the value is left out")
    func invalidName() throws {
        let connection = LoggedConnection(level: .trace)
        defer { connection.close() }

        try connection.receive(.GET, "/mcp", headers: ["X-API Key": "secret"])

        #expect(connection.log == [LogLine(.trace, "GET /mcp HTTP/1.1\nX-API Key: <redacted>\n\n")])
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

    @Test("The session ID in the path of a message endpoint is abbreviated however it is written", arguments: [
        ("/messages/6F9619FF%2D8B86%2dD011%2DB42D%2D00C04FC964FF", "/messages/6F9619FF"),
        ("/messages/%36F9619F%46-8B86-D011-B42D-00C04FC964%46%66", "/messages/%36F9619F%46"),
        ("/messages//6F9619FF-8B86-D011-B42D-00C04FC964FF?key=secret", "/messages//6F9619FF?<redacted>"),
        ("/to/http%3A%2F%2Fhost%2Fmessages%2F6f9619ff-8b86-d011-b42d-00c04fc964ff",
         "/to/http%3A%2F%2Fhost%2Fmessages%2F6f9619ff")
    ])
    func encodedSessionID(target: String, logged: String) throws {
        let connection = LoggedConnection(level: .trace)
        defer { connection.close() }

        try connection.receive(.POST, target, headers: ["X-Original-URI": target])

        #expect(connection.log == [LogLine(.trace, "POST \(logged) HTTP/1.1\nX-Original-URI: \(logged)\n\n")])
    }

    @Test("The stream of another route is logged in one piece, because its parts can split a token", arguments: [
        ("GET", "/events"), ("GET", "/mcp/events"), ("POST", "/mcp/events")
    ])
    func eventsOfOtherRoute(method: String, target: String) throws {
        let connection = LoggedConnection(level: .trace)
        defer { connection.close() }

        try connection.receive(HTTPMethod(rawValue: method), target)
        try connection.send(headers: ["Content-Type": "text/event-stream"], body: [
            #"data: {"accessToken":"sec"#, "ret\"}\n\n"
        ])

        #expect(connection.log == [
            LogLine(.trace, "\(method) \(target) HTTP/1.1\n\n"),
            LogLine(.trace, """
                HTTP/1.1 200 OK
                Content-Type: text/event-stream

                data: {"accessToken":"<redacted>"}



                """)
        ])
    }

    @Test("The access token that a message carries is left out, even if it arrives in two parts", arguments: [
        "accessToken", #"access\u0054oken"#, #"\u0061\u0063\u0063\u0065\u0073\u0073\u0054\u006f\u006B\u0065\u006e"#
    ])
    func accessTokenInMessage(key: String) throws {
        let connection = LoggedConnection(level: .trace)
        defer { connection.close() }

        try connection.receive(.POST, "/mcp", body: [
            #"{"params":{"_meta":{"\#(key)" : "sec\"#, #""ret\\","progressToken":"p"}},"id":2}"#
        ])

        #expect(connection.log == [
            LogLine(.trace, """
                POST /mcp HTTP/1.1

                {"params":{"_meta":{"\(key)" : "<redacted>","progressToken":"p"}},"id":2}

                """)
        ])
    }

    @Test("A body is left out if trace was not on for all of it, because the rest can begin inside a token")
    func levelChangedInsideBody() throws {
        let body = #"{"params":{"_meta":{"accessToken":"secret"}},"id":2}"#
        let leftOut = [
            LogLine(.trace, "POST /mcp HTTP/1.1\n\n[52 bytes left out, trace was not on for all of them]\n")
        ]
        for index in body.indices.dropFirst() {
            let (start, rest) = (body[..<index], body[index...])
            let (middle, end) = (rest.prefix(12), rest.dropFirst(12))
            #expect(try log(ofBody: [(.info, start), (.trace, rest)]) == leftOut, "raised before \(rest)")
            #expect(try log(ofBody: [(.trace, start), (.info, middle), (.trace, end)]) == leftOut, "off for \(middle)")
        }
    }

    /// What a request leaves in the log if the level changes between the parts of its body.
    private func log(ofBody parts: [(level: Logger.Level, text: Substring)]) throws -> [LogLine] {
        let connection = LoggedConnection(level: .info)
        defer { connection.close() }
        try connection.receive(.head(.init(version: .http1_1, method: .POST, uri: "/mcp")))
        for part in parts {
            connection.level.value = part.level
            try connection.receive(.body(ByteBuffer(substring: part.text)))
        }
        try connection.receive(.end(nil))
        return connection.log
    }
}
#endif
