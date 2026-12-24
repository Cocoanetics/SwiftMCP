// Expanding a macro needs parts of swift-syntax that Package.swift adds to the tests on these platforms only.
#if os(macOS) || os(Linux)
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
            let result = try await item(id: id)
            return GenericResourceContent.fromResult(
                result as Any,
                uri: requestedUri,
                mimeType: overrideMimeType
            )
            """
        #expect(withoutWhitespace(expansion).contains(withoutWhitespace(resultHandling)))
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
