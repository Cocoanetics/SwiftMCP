import Foundation
import Testing
@testable import SwiftMCP

/// A server whose resources may have nothing to return for a URI.
@MCPServer(name: "OptionalResourceServer", version: "1.0")
actor OptionalResourceServer {
    struct Conversation: Codable, Sendable, Equatable {
        let id: String
    }

    /// The conversation of a session, if it has one.
    /// - Parameter sessionID: The session to look up
    @MCPResource(
        "chief://conversation?sessionID={sessionID}",
        name: "chief_conversation",
        mimeType: "application/json"
    )
    func conversation(sessionID: String) async throws -> Conversation? {
        sessionID == "known" ? Conversation(id: "a") : nil
    }

    /// The text of a note, if there is one.
    /// - Parameter name: The note to look up
    @MCPResource("note://{name}")
    func note(name: String) -> String? {
        name == "known" ? "Hello" : nil
    }

    /// The bytes of an attachment, if there is one.
    /// - Parameter name: The attachment to look up
    @MCPResource("attachment://{name}")
    func attachment(name: String) -> Data? {
        name == "known" ? Data([1, 2, 3]) : nil
    }
}

/// What a client reads from a resource whose function returns an Optional.
@Suite("Optional resource results", .tags(.unit))
struct OptionalResourceResultTests {
    @Test("A value is returned as if the function were not Optional", arguments: [
        ("chief://conversation?sessionID=known", "application/json", "{\n  \"id\" : \"a\"\n}"),
        ("note://known", "text/plain", "Hello"),
        ("attachment://known", "application/json", "\"AQID\"")
    ])
    func value(uri: String, mimeType: String, text: String) async throws {
        let contents = try await OptionalResourceServer().getResource(uri: try #require(URL(string: uri)))

        #expect(contents.count == 1)
        #expect(contents.first?.mimeType == mimeType)
        #expect(contents.first?.text == text)
    }

    @Test("Nothing to return reads as JSON null", arguments: [
        "chief://conversation?sessionID=unknown",
        "note://unknown",
        "attachment://unknown"
    ])
    func missingValue(uri: String) async throws {
        let contents = try await OptionalResourceServer().getResource(uri: try #require(URL(string: uri)))

        #expect(contents.count == 1)
        #expect(contents.first?.mimeType == "application/json")
        #expect(contents.first?.text == "null")
    }

    @Test("A typed call keeps the Optional, with a value and without")
    func typedValue() async throws {
        let server = OptionalResourceServer()

        let known = try await server.callResourceTyped("conversation", arguments: ["sessionID": "known"])
        #expect((known as? OptionalResourceServer.Conversation)?.id == "a")

        let unknown = try await server.callResourceTyped("conversation", arguments: ["sessionID": "unknown"])
        // The outer Optional is the cast, the inner one the result.
        let cast = try #require(unknown as? OptionalResourceServer.Conversation?, "The cast failed")
        #expect(cast == nil)
        #expect(type(of: unknown) == OptionalResourceServer.Conversation?.self)
    }
}
