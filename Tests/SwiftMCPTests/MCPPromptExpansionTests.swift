// Expanding a macro needs parts of swift-syntax that Package.swift adds to the tests on these platforms only.
#if os(macOS) || os(Linux)
import SwiftParser
import SwiftSyntaxMacroExpansion
import Testing
@testable import SwiftMCPMacros

/// What the wrapper that `@MCPPrompt` generates does with the result of the function.
@Suite("@MCPPrompt expansion")
struct MCPPromptExpansionTests {
    /// An Optional that becomes `Any` implicitly is a warning in the module of the function's author, who
    /// cannot change the generated code.
    @Test(
        "The result is passed on as Any explicitly",
        arguments: ["String?", "Optional<String>", "PromptMessage?", "[PromptMessage]?", "Agenda?", "[PromptMessage]"]
    )
    func resultBecomesAnyExplicitly(returnType: String) {
        let source = """
            actor Server {
                /// Reminds of a topic.
                @MCPPrompt
                func reminder(topic: String) async throws -> \(returnType) {
                    try await load(topic)
                }
            }
            """
        let expansion = Parser.parse(source: source).expand(
            macros: ["MCPPrompt": MCPPromptMacro.self],
            contextGenerator: { _ in BasicMacroExpansionContext() }
        ).description
        let resultHandling = """
            let result = try await reminder(topic: topic)
            return PromptMessage.fromResult(result as Any)
            """
        // The layout of an expansion is up to swift-syntax and differs between its versions.
        #expect(expansion.filter { !$0.isWhitespace }.contains(resultHandling.filter { !$0.isWhitespace }))
    }
}
#endif
