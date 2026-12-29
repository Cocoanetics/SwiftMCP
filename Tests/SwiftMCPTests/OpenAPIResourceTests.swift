import Testing
import SwiftCross
@testable import SwiftMCP

@MCPServer(name: "OpenAPITestServer", version: "1.0")
final class OpenAPITestServer {

    /// A test tool
    @MCPTool
    func testTool(message: String) -> String {
        return "Tool: \(message)"
    }

    @MCPResource("api://test/{id}")
    func testResource(id: Int) -> String {
        return "Resource: \(id)"
    }
}

@MCPServer(name: "TypedHistoryServer", version: "1.0")
final class TypedHistoryServer {
    struct History: Codable, Sendable, Equatable {
        let days: Int
        let samples: [Double]
    }

    /// The samples of the last days.
    @MCPResource("history://samples/{days}", name: "Sample history")
    func history(days: Int = 2) -> History {
        History(days: days, samples: Array(repeating: 0.5, count: days))
    }
}

@Suite("OpenAPI Resource Tests", .tags(.openAPI, .unit))
struct OpenAPIResourceTests {

    @Test("OpenAPI spec includes both tools and resources")
    func openAPISpecIncludesBothToolsAndResources() async throws {
        let server = OpenAPITestServer()
        let spec = await OpenAPISpec(server: server, scheme: "https", host: "example.com")

        // Should have 2 paths: one for the tool and one for the resource
        #expect(spec.paths.count == 2)

        // Check that both tool and resource are included
        let pathKeys = Set(spec.paths.keys)
        #expect(pathKeys.contains("/openapitestserver/testTool"))
        #expect(pathKeys.contains("/openapitestserver/testResource"))

        // Verify both have POST operations
        #expect(spec.paths["/openapitestserver/testTool"]?.post != nil)
        #expect(spec.paths["/openapitestserver/testResource"]?.post != nil)

        // Verify the resource function has the correct parameter
        let resourceOperation = spec.paths["/openapitestserver/testResource"]?.post
        #expect(resourceOperation?.requestBody != nil)

        // The resource should have an 'id' parameter
        if case let .object(inputSchema, _) = resourceOperation?.requestBody?.content["application/json"]?.schema {
            #expect(inputSchema.properties.keys.contains("id"))
            #expect(inputSchema.required.contains("id"))
        } else {
            throw TestError("Expected object schema for resource input")
        }
    }

    @Test("Resource function can be called via HTTP handler")
    func resourceFunctionCanBeCalledViaHTTPHandler() async throws {
        let server = OpenAPITestServer()

        // Test that the resource function can be called as a function
        let result = try await server.callResourceAsFunction("testResource", arguments: ["id": 42])

        // Should return the resource content
        #expect(result as? String == "Resource: 42")
    }

    @Test("A typed call returns the struct itself, the call for OpenAPI its JSON text")
    func typedCallReturnsTheStruct() async throws {
        let server = TypedHistoryServer()

        let typed = try await server.callResourceTyped("history", arguments: ["days": 3])
        #expect(typed as? TypedHistoryServer.History == .init(days: 3, samples: [0.5, 0.5, 0.5]))

        let serialized = try await server.callResourceAsFunction("history", arguments: ["days": 3])
        let text = try #require(serialized as? String)
        let decoded = try JSONDecoder().decode(TypedHistoryServer.History.self, from: Data(text.utf8))
        #expect(decoded == .init(days: 3, samples: [0.5, 0.5, 0.5]))
    }

    #if Server && OpenAPI
    @Test("The OpenAPI endpoint answers a resource call with the serialized text")
    func endpointAnswersWithText() async throws {
        let transport = HTTPSSETransport(server: TypedHistoryServer(), host: "127.0.0.1", port: 0)
        transport.serveOpenAPI = true
        try await transport.start()
        defer { Task { try? await transport.stop() } }

        let url = try #require(URL(string: "http://127.0.0.1:\(transport.port)/typedhistoryserver/history"))
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(#"{"days": 1}"#.utf8)

        let (data, response) = try await URLSession.forTest().data(for: request)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        let text = try JSONDecoder().decode(String.self, from: data)
        let history = try JSONDecoder().decode(TypedHistoryServer.History.self, from: Data(text.utf8))
        #expect(history == .init(days: 1, samples: [0.5]))
    }
    #endif
}

// MARK: - Test Tags Extension
extension Tag {
    @Tag static var openAPI: Self
}
