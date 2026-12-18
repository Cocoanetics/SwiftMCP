#if !Client
import Foundation

/// Stand-in for the MCP client proxy when the `Client` trait is disabled.
///
/// `@MCPServer` always emits a nested `Client` type that stores an
/// `MCPServerProxy`, and package-trait conditions are not visible in the
/// consumer's module, so the macro cannot leave it out. This declaration lets
/// that generated code compile in a server-only build. It has no initializer,
/// so no instance can exist and none of these methods can be reached; enable
/// the `Client` trait for the real proxy.
///
/// Keep the methods in step with the `proxy.` calls the macro generates; the
/// `Tests/Fixtures/ServerOnlyConsumer` package, built in CI, catches a gap.
public final actor MCPServerProxy {
    private init() {}

    public func callTool(_ name: String, arguments: JSONDictionary = [:]) async throws -> String {
        throw Self.unavailable
    }

    public func listResources() async throws -> [SimpleResource] {
        throw Self.unavailable
    }

    public func listResourceTemplates() async throws -> [SimpleResourceTemplate] {
        throw Self.unavailable
    }

    public func readResource(uri: URL) async throws -> [GenericResourceContent] {
        throw Self.unavailable
    }

    public func listPrompts() async throws -> [Prompt] {
        throw Self.unavailable
    }

    public func getPrompt(name: String, arguments: JSONDictionary = [:]) async throws -> PromptResult {
        throw Self.unavailable
    }

    private static var unavailable: MCPServerProxyError {
        .notImplemented("MCPServerProxy requires the SwiftMCP `Client` trait")
    }
}
#endif
