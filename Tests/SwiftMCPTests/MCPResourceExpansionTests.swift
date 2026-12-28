// Expanding a macro needs parts of swift-syntax that Package.swift adds to the tests on these platforms only.
#if os(macOS) || os(Linux)
import Foundation
import SwiftParser
import SwiftSyntaxMacroExpansion
import Testing
@testable import SwiftMCPMacros

/// What the wrapper that `@MCPResource` generates does with the result of the function.
@Suite("@MCPResource expansion")
struct MCPResourceExpansionTests {
    /// An Optional that becomes `Any` implicitly is a warning in the module of the function's author, who
    /// cannot change the generated code.
    @Test(
        "A result without a conversion of its own is passed on as Any explicitly",
        arguments: ["Item?", "Optional<Item>", "String?", "Data?", "[Item]", "Int"]
    )
    func resultBecomesAnyExplicitly(returnType: String) {
        let expansion = expand("""
            actor Server {
                @MCPResource("item://{id}")
                func item(id: String) async throws -> \(returnType) {
                    try await load(id)
                }
            }
            """)
        let resultHandling = """
            let result: \(returnType) = try await __mcpResourceValue_item(params)
            return GenericResourceContent.fromResult(
                result as Any,
                uri: requestedUri,
                mimeType: overrideMimeType
            )
            """
        #expect(withoutWhitespace(expansion).contains(withoutWhitespace(resultHandling)))
    }

    @Test("Only one function reads the arguments and calls the resource; the two others call it")
    func argumentsAreReadOnce() {
        let expansion = withoutWhitespace(expand("""
            actor Server {
                @MCPResource("item://{id}/{page}")
                func item(id: String, page: Int) async throws -> Item {
                    try await load(id, page)
                }
            }
            """))
        #expect(occurrences(of: "params.extractValue(", in: expansion) == 2)
        #expect(occurrences(of: "tryawaititem(id:id,page:page)", in: expansion) == 1)
        #expect(occurrences(of: "tryawait__mcpResourceValue_item(params)", in: expansion) == 2)
    }

    @Test("All three functions stay in the isolation of the resource")
    func attributesPropagate() {
        let expansion = withoutWhitespace(expand("""
            final class Server {
                @MCPResource("item://all")
                @MainActor
                func item() -> Item { Item() }
            }
            """))
        for name in ["__mcpResourceValue_item", "__mcpResourceCall_item", "__mcpResourceTypedCall_item"] {
            #expect(expansion.contains("@MainActorprivatefunc\(name)("))
        }
    }

    /// A constant whose type is inferred as `Void` is a warning.
    @Test("The type of a Void result is not inferred")
    func voidResultHasAType() {
        let expansion = withoutWhitespace(expand("""
            actor Server {
                @MCPResource("item://refresh")
                func refresh() {}
            }
            """))
        #expect(occurrences(of: "letresult:Void=", in: expansion) == 2)
        #expect(!expansion.contains("letresult="))
    }

    @Test("The result type is checked before the resource runs")
    func typeIsCheckedFirst() {
        let expansion = withoutWhitespace(expand("""
            actor Server {
                @MCPResource("item://all")
                func item() -> Item? { nil }
            }
            """))
        #expect(expansion.contains(withoutWhitespace("""
            let erase = try MCPResourceResultErasure.erasure(of: Item?.self, resource: "item")
            let result: Item? = try await __mcpResourceValue_item(params)
            return erase(result)
            """)))
    }

    private func occurrences(of part: String, in code: String) -> Int {
        code.components(separatedBy: part).count - 1
    }

    private func expand(_ source: String) -> String {
        Parser.parse(source: source).expand(
            macros: ["MCPResource": MCPResourceMacro.self],
            contextGenerator: { _ in BasicMacroExpansionContext() }
        ).description
    }

    /// The layout of an expansion is up to swift-syntax and differs between its versions.
    private func withoutWhitespace(_ code: String) -> String {
        code.filter { !$0.isWhitespace }
    }
}
#endif
