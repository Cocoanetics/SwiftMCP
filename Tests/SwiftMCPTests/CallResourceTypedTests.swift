import Foundation
import Testing
import SwiftMCP

/// Fails the test when something encodes it.
private struct NeverEncoded: Encodable, Sendable {
    let id: Int

    func encode(to encoder: any Encoder) throws {
        Issue.record("The result was encoded")
        var container = encoder.singleValueContainer()
        try container.encode(id)
    }
}

/// A result that is `Sendable` but not `Encodable`.
private struct Token: Sendable, Equatable {
    let id: Int
}

/// A result that must not leave the isolation of its resource. In the Swift 6 language mode
/// the metadata of a resource does not accept such a type, so no server here returns it.
private final class Draft {
    var title = "Draft"
}

@available(*, unavailable)
extension Draft: Sendable {}

@MCPServer(name: "TypedResources", generateClient: false)
private actor TypedResourceServer {
    private(set) var refreshCalls = 0

    /// A page of items.
    @MCPResource("typed://items/{kind}?page={page}", name: "Item page")
    func items(kind: String, page: Int = 7) throws -> [String] {
        guard kind != "broken" else { throw TestError("broken") }
        return [kind, String(page)]
    }

    @MCPResource("typed://encoded")
    func neverEncoded() -> NeverEncoded { NeverEncoded(id: 1) }

    @MCPResource("typed://token")
    func token() async -> Token { Token(id: 5) }

    @MCPResource("typed://bytes")
    func bytes() -> Data { Data([1, 2, 3]) }

    @MCPResource("typed://refresh")
    func refresh() { refreshCalls += 1 }

    @MCPResource("typed://contents")
    func contents() -> [GenericResourceContent] {
        ["first", "second"].map { GenericResourceContent(uri: URL(fileURLWithPath: "/"), text: $0) }
    }

    @MCPResource("typed://no-contents")
    func noContents() -> [GenericResourceContent] { [] }
}

@MCPExtension("Extras")
extension TypedResourceServer {
    @MCPResource("extra://token/{id}")
    func extraToken(id: Int = 3) -> Token { Token(id: id) }
}

/// A class whose resources run on the main actor.
@MCPServer(name: "MainActorResources", generateClient: false)
private final class MainActorResourceServer: Sendable {
    @MCPResource("main://token/{id}")
    @MainActor
    func token(id: Int) -> Token {
        MainActor.preconditionIsolated()
        return Token(id: id)
    }
}

@MCPServer(name: "StructResources", generateClient: false)
private struct StructResourceServer {
    @MCPResource("struct://token")
    func token() -> Token { Token(id: 1) }
}

/// Conforms by hand and was written before the typed call existed.
private struct HandWrittenServer: MCPResourceProviding {
    var mcpResourceTemplates: [MCPResourceTemplate] { get async { [] } }

    func getResource(uri: URL) async throws -> [MCPResourceContent] { [] }
}

@Suite("Calling a resource for its own result", .tags(.unit))
struct CallResourceTypedTests {
    @Test("Arguments are completed and converted as for the serializing call")
    func arguments() async throws {
        let server = TypedResourceServer()

        let defaulted = try await server.callResourceTyped("items", arguments: ["kind": "a"])
        #expect(defaulted as? [String] == ["a", "7"])

        let converted = try await server.callResourceTyped("items", arguments: ["kind": "a", "page": "2"])
        #expect(converted as? [String] == ["a", "2"])
    }

    @Test("Missing and invalid arguments and errors of the function are thrown")
    func argumentErrors() async throws {
        let server = TypedResourceServer()

        await #expect {
            try await server.callResourceTyped("items", arguments: [:])
        } throws: { error in
            guard case MCPToolError.missingRequiredParameter(parameterName: "kind") = error else { return false }
            return true
        }
        await #expect(throws: MCPToolError.self) {
            try await server.callResourceTyped("items", arguments: ["kind": "a", "page": "many"])
        }
        await #expect(throws: TestError.self) {
            try await server.callResourceTyped("items", arguments: ["kind": "broken"])
        }
    }

    @Test("Only the function name finds a resource", arguments: ["unknown", "Item page", "typed://token"])
    func unknownName(name: String) async throws {
        let server = TypedResourceServer()

        await #expect { try await server.callResourceTyped(name, arguments: [:]) } throws: { error in
            isNotFound(error, name: name)
        }
    }

    @Test("The result is not encoded")
    func resultIsNotEncoded() async throws {
        let server = TypedResourceServer()

        let typed = try await server.callResourceTyped("neverEncoded", arguments: [:])
        #expect((typed as? NeverEncoded)?.id == 1)

        // The other call does encode it, so the check above can fail.
        await withKnownIssue {
            _ = try await server.callResourceAsFunction("neverEncoded", arguments: [:])
        }
    }

    @Test("Data, Void and a result that is not Encodable come back as they are")
    func otherResults() async throws {
        let server = TypedResourceServer()

        #expect(try await server.callResourceTyped("bytes", arguments: [:]) as? Data == Data([1, 2, 3]))
        #expect(try await server.callResourceTyped("token", arguments: [:]) as? Token == Token(id: 5))
        #expect(try await server.callResourceTyped("refresh", arguments: [:]) is Void)
        #expect(await server.refreshCalls == 1)
        let contents = try await server.callResourceTyped("contents", arguments: [:])
        #expect((contents as? [GenericResourceContent])?.compactMap(\.text) == ["first", "second"])
    }

    @Test("The serializing call still returns the text of the first content", arguments: [
        ("bytes", ""), ("refresh", ""), ("noContents", ""), ("contents", "first")
    ])
    func serializedText(name: String, text: String) async throws {
        let result = try await TypedResourceServer().callResourceAsFunction(name, arguments: [:])
        #expect(result as? String == text)
    }

    @Test("A type that is not Sendable has no erasure, one that is keeps its value")
    func erasure() throws {
        #expect(throws: MCPTypedResourceError.unsupportedResult(resource: "draft", type: "Draft")) {
            _ = try MCPResourceResultErasure.erasure(of: Draft.self, resource: "draft")
        }
        #expect(throws: MCPTypedResourceError.unsupportedResult(resource: "drafts", type: "Array<Draft>")) {
            _ = try MCPResourceResultErasure.erasure(of: [Draft].self, resource: "drafts")
        }
        let erase = try MCPResourceResultErasure.erasure(of: Token.self, resource: "token")
        #expect(erase(Token(id: 4)) as? Token == Token(id: 4))
    }

    @Test("Resources on the main actor of a class can be called")
    func mainActorResources() async throws {
        let server = MainActorResourceServer()

        #expect(try await server.callResourceTyped("token", arguments: ["id": 9]) as? Token == Token(id: 9))
    }

    @Test("A struct server can be called through the protocol")
    func structServer() async throws {
        let server: any MCPResourceProviding = StructResourceServer()

        #expect(try await server.callResourceTyped("token", arguments: [:]) as? Token == Token(id: 1))
    }

    @Test("A server that conforms by hand finds no resource function")
    func handWrittenServer() async throws {
        await #expect { try await HandWrittenServer().callResourceTyped("token", arguments: [:]) } throws: { error in
            isNotFound(error, name: "token")
        }
    }

    @Test("Resources of a registered extension are found, also after registering it twice")
    func extensionResources() async throws {
        let server = TypedResourceServer()
        await #expect(throws: MCPResourceError.self) {
            try await server.callResourceTyped("extraToken", arguments: [:])
        }

        await TypedResourceServer.Extras.register(in: server)
        await TypedResourceServer.Extras.register(in: server)

        #expect(await server.mcpResourceMetadata.filter { $0.functionMetadata.name == "extraToken" }.count == 1)
        #expect(try await server.callResourceTyped("extraToken", arguments: [:]) as? Token == Token(id: 3))
    }

    @Test("A contribution without a typed dispatcher says so, even if a later one has it")
    func contributionWithoutTypedDispatcher() async throws {
        let server = TypedResourceServer()
        let contribution = MCPExtensionContribution<TypedResourceServer>(
            resourceMetadata: TypedResourceServer.Extras.resourceMetadata,
            resourceDispatcher: TypedResourceServer.Extras.callResource
        )
        #expect(contribution.typedResourceDispatcher == nil)
        await server.__mcpRegisterExtension(contribution, byID: ObjectIdentifier(Self.self))
        await TypedResourceServer.Extras.register(in: server)

        await #expect(throws: MCPTypedResourceError.dispatchUnavailable(resource: "extraToken")) {
            try await server.callResourceTyped("extraToken", arguments: [:])
        }
        let serialized = try await server.callResourceAsFunction("extraToken", arguments: [:])
        #expect((serialized as? String)?.contains("3") == true)
    }

    private func isNotFound(_ error: any Error, name: String) -> Bool {
        guard case MCPResourceError.notFound(uri: "function://\(name)") = error else { return false }
        return true
    }
}
