//
//  LogRedactionTests.swift
//  SwiftMCP
//
//  The forms in which the library logs session IDs, URLs, messages and errors. Without a
//  trait, because the core uses them in every build.
//

import Foundation
import Testing
@testable import SwiftMCP

@Suite("Forms for the log", .tags(.unit))
struct LogRedactionTests {
    private static let session = "6F9619FF-8B86-D011-B42D-00C04FC964FF"

    @Test("A session ID is shown by its first eight characters, a short one of another server not at all")
    func sessionIDs() throws {
        #expect(try #require(UUID(uuidString: Self.session)).abbreviated == "6F9619FF")
        #expect(Self.session.lowercased().abbreviatedSessionID == "6f9619ff")
        #expect("0123456789abcdef".abbreviatedSessionID == "01234567")
        #expect("0123456789abcde".abbreviatedSessionID == "<redacted>")
        #expect("".abbreviatedSessionID == "<redacted>")
    }

    @Test("Session IDs in a text are abbreviated in upper and lower case, and the rest stays")
    func sessionIDsInText() {
        let text = "No \(Self.session), no \(Self.session.lowercased()), no other-session-of-mine."
        #expect(text.abbreviating(sessionIDs: Self.session, nil, "other-session-of-mine", "")
            == "No 6F9619FF, no 6F9619FF, no other-se.")
        #expect(text.abbreviating(sessionIDs: nil) == text)
    }

    @Test("A URL is shown without user, password, query and fragment", arguments: [
        ("/authorize?state=secret&code_challenge=secret", "/authorize?<redacted>"),
        ("https://host.example/callback#access_token=secret", "https://host.example/callback#<redacted>"),
        ("https://user:secret@host.example:8080/mcp", "https://host.example:8080/mcp"),
        ("https://user:p%2Fsecret@host.example/mcp?key=secret", "https://host.example/mcp?<redacted>"),
        ("https://user:p@secret@host.example/mcp", "https://host.example/mcp"),
        ("//secret@host.example/mcp", "//host.example/mcp"),
        ("/to/https%3A%2F%2Fuser%3Asecret%40host.example%2Fmcp%3Fkey%3Dsecret",
         "/to/https%3A%2F%2Fhost.example%2Fmcp%3F<redacted>"),
        ("/messages/6F9619FF-8B86-D011-B42D-00C04FC964FF?key=secret", "/messages/6F9619FF?<redacted>"),
        // Nothing secret in these.
        ("https://host.example/@alice/notes", "https://host.example/@alice/notes"),
        ("mailto:alice@host.example", "mailto:alice@host.example"),
        ("/mcp", "/mcp")
    ])
    func urls(url: String, shown: String) {
        #expect(url.redactedURL == shown)
    }

    @Test("A message is shown without its access token and with the session ID abbreviated", arguments: [
        (#"{"_meta":{"accessToken":"sec\"ret\\","progressToken":"p"}}"#,
         #"{"_meta":{"accessToken":"<redacted>","progressToken":"p"}}"#),
        (#"{"accessToken" : "secret"}{"access\u0054oken":"secret"}"#,
         #"{"accessToken" : "<redacted>"}{"access\u0054oken":"<redacted>"}"#),
        ("event: endpoint\ndata: http://localhost/messages/6F9619FF-8B86-D011-B42D-00C04FC964FF\n\n",
         "event: endpoint\ndata: http://localhost/messages/6F9619FF\n\n")
    ])
    func messages(message: String, shown: String) {
        #expect(message.redactedMessage == shown)
    }

    @Test("A URLError is shown with its code and the redacted URL, also as an NSError")
    func urlErrors() throws {
        let url = try #require(URL(string: "https://user:secret@host.example/messages/\(Self.session)?key=secret"))
        let userInfo = [NSURLErrorFailingURLErrorKey: url]
        let errors: [any Error] = [
            URLError(.timedOut, userInfo: userInfo),
            NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut, userInfo: userInfo)
        ]
        for error in errors {
            #expect(error.redactedDescription
                .hasSuffix(" (URLError -1001, https://host.example/messages/6F9619FF?<redacted>)"))
            #expect(!error.redactedDescription.contains("secret"))
        }
        #expect(URLError(.timedOut).redactedDescription.hasSuffix(" (URLError -1001)"))
    }

    @Test("Any other error is shown as it describes itself")
    func otherErrors() {
        struct Failure: Error { let reason = "full" }
        #expect(Failure().redactedDescription == String(describing: Failure()))
    }
}
