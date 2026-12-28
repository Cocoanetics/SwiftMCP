//
//  MCPMacros.swift
//  SwiftMCP
//
//  Created by Oliver Drobnik on 08.03.25.
//

import Foundation

/**
 Macros for the Model Context Protocol (MCP).

 This file contains macro declarations that are used to automatically
 generate metadata for functions and classes in the MCP.
 */

/// Naming convention to apply to all tools on an `@MCPServer`.
///
/// When set on `@MCPServer(toolNaming:)`, every `@MCPTool` function name
/// is transformed to the chosen convention **unless** the tool provides an
/// explicit `name:` override (which always wins).
///
/// Example:
/// ```swift
/// @MCPServer(toolNaming: .snakeCase)
/// class MyServer {
///     @MCPTool               // → "list_windows"
///     func listWindows() -> [Window]
///
///     @MCPTool(name: "health") // → "health" (explicit override wins)
///     func checkHealth() -> Status
/// }
/// ```
public enum MCPToolNaming {
    /// Use the Swift function name unchanged (default).
    case functionName
    /// Convert camelCase to snake_case (e.g. `listWindows` → `list_windows`).
    case snakeCase
    /// Convert camelCase to PascalCase (e.g. `listWindows` → `ListWindows`).
    case pascalCase
}

/// A macro that automatically extracts parameter information from a function declaration.
///
/// Apply this macro to functions that should be exposed to AI models.
/// It will generate metadata about the function's parameters, return type, and description.
///
/// Example:
/// ```swift
/// @MCPTool(description: "Adds two numbers")
/// func add(a: Int, b: Int) -> Int {
///     return a + b
/// }
///
/// // With a custom tool name
/// @MCPTool(name: "list_all_windows")
/// func listWindows() -> [Window]  // exposed as "list_all_windows"
///
/// // With hints using OptionSet API (preferred)
/// @MCPTool(hints: [.readOnly])
/// func search(query: String) -> [Result]
///
/// @MCPTool(hints: [.destructive, .openWorld])
/// func deleteAccount(id: String) -> Bool
///
/// @MCPTool(hints: [.idempotent])
/// func updateSetting(key: String, value: String) -> Bool
/// ```
///
/// - Parameters:
///   - name: Optional custom tool name override. If nil, uses the Swift function name.
///   - description: Optional override for the function's documentation description
///   - hints: OptionSet of tool behavior hints (preferred API)
///   - isConsequential: Whether the function's actions are consequential (defaults to true,
///     deprecated - use hints instead)
///   - readOnlyHint: If true, the tool does not modify its environment
///     (deprecated - use hints: [.readOnly])
///   - destructiveHint: If true (and readOnlyHint is false), tool may perform destructive updates
///     (deprecated - use hints: [.destructive])
///   - idempotentHint: If true, calling multiple times with same args has no additional effect
///     (deprecated - use hints: [.idempotent])
///   - openWorldHint: If true, tool may interact with external entities
///     (deprecated - use hints: [.openWorld])
///   - headerParameters: Names of parameters that modern (`2026-07-28`) clients
///     mirror into `Mcp-Param-{name}` HTTP headers (the `x-mcp-header`
///     inputSchema annotation). Each name must match a parameter of the function.
///   - taskSupport: Server-side opt-in for the official Tasks extension
///     (`io.modelcontextprotocol/tasks`). Defaults to ``MCPTaskSupport/forbidden``.
@attached(peer, names: prefixed(__mcpMetadata_), prefixed(__mcpCall_))
public macro MCPTool(
    name: String? = nil,
    description: String? = nil,
    hints: MCPToolHints = [],
    isConsequential: Bool = true,
    readOnlyHint: Bool? = nil,
    destructiveHint: Bool? = nil,
    idempotentHint: Bool? = nil,
    openWorldHint: Bool? = nil,
    headerParameters: [String] = [],
    taskSupport: MCPTaskSupport = .forbidden
) = #externalMacro(module: "SwiftMCPMacros", type: "MCPToolMacro")

/// A macro that exposes an AppIntent as an MCP tool.
///
/// Apply this macro to AppIntent types to generate tool metadata and a wrapper
/// that maps MCP arguments to intent parameters.
///
/// Example:
/// ```swift
/// @MCPAppIntentTool(description: "Lists recent orders", hints: [.readOnly])
/// struct ListRecentOrdersIntent: AppIntent { ... }
/// ```
///
/// - Parameters:
///   - description: Optional override for the intent's description
///   - hints: OptionSet of tool behavior hints (preferred API)
///   - isConsequential: Whether the function's actions are consequential (defaults to true,
///     deprecated - use hints instead)
@attached(member, names: named(mcpToolMetadata), named(mcpPerform))
@attached(extension, conformances: MCPAppIntentTool)
public macro MCPAppIntentTool(
    description: String? = nil,
    hints: MCPToolHints = [],
    isConsequential: Bool = true
) = #externalMacro(module: "SwiftMCPMacros", type: "MCPAppIntentToolMacro")

/// A macro that adds a `mcpTools` property to a class to aggregate function metadata.
///
/// Apply this macro to classes that contain `MCPTool` annotated methods.
/// It will generate a property that returns an array of `MCPTool` objects
/// representing all the functions in the class.
/// It also automatically adds the `MCPServer` protocol conformance.
///
/// Example:
/// ```swift
/// @MCPServer
/// class Calculator {
///     @MCPTool(description: "Adds two numbers")
///     func add(a: Int, b: Int) -> Int {
///         return a + b
///     }
/// }
/// ```
@attached(
    member,
    names:
        named(callTool),
        named(mcpToolMetadata),
        named(__mcpServerName),
        named(__mcpServerVersion),
        named(__mcpServerDescription),
        named(__mcpServerTitle),
        named(__mcpServerWebsiteUrl),
        named(__mcpServerInstructions),
        named(mcpResourceMetadata),
        named(mcpResources),
        named(mcpStaticResources),
        named(mcpResourceTemplates),
        named(getResource),
        named(__callResourceFunction),
        named(__callResourceFunctionTyped),
        named(__prepareResourceFunctionCall),
        named(callResourceAsFunction),
        named(callResourceTyped),
        named(mcpPromptMetadata),
        named(callPrompt),
        named(mcpEventMetadata),
        named(Client),
        named(__mcpExtensionContributions),
        named(__mcpRegisterExtension),
        named(__mcpRegisteredExtensionIDs),
        named(__MCPExtensionStorage),
        named(__mcpExtensionStorageBox)
)
@attached(memberAttribute)
@attached(
    extension,
    conformances: MCPServer, MCPToolProviding, MCPResourceProviding, MCPPromptProviding, MCPEventProviding
)
public macro MCPServer(
    name: String? = nil,
    version: String? = nil,
    description: String? = nil,
    title: String? = nil,
    websiteUrl: String? = nil,
    instructions: String? = nil,
    toolNaming: MCPToolNaming = .functionName,
    generateClient: Bool = true
) = #externalMacro(module: "SwiftMCPMacros", type: "MCPServerMacro")

// `@Schema` now lives in JSONFoundation (its own `JSONFoundationMacros` plugin),
// alongside the schema model it targets (`SchemaMetadata`, `SchemaRepresentable`).
// `Exports.swift` re-exports JSONFoundation, so `import SwiftMCP` still provides
// `@Schema` unchanged — it is no longer declared or implemented here.

/// Macro for validating resource functions against a URI template.
/// 
/// Apply this macro to functions that should be exposed as MCP resources.
/// It will generate metadata about the function's parameters, return type, and URI template.
///
/// Example usage:
/// ```swift
/// @MCPResource("users://{user_id}/profile?locale={lang}")
/// func getUserProfile(user_id: Int, lang: String = "en") -> ProfileResource
/// 
/// @MCPResource(["users://{user_id}/profile", "users://{user_id}"])
/// func getUserProfile(user_id: Int, lang: String = "en") -> ProfileResource
/// ```
///
/// Clients read the function's result serialized, as text or as a blob. Swift code that has
/// the server can call the function by its name for the value itself, if its type is
/// `Sendable`: ``MCPResourceProviding/callResourceTyped(_:arguments:)``.
@attached(
    peer,
    names:
        prefixed(__mcpResourceMetadata_),
        prefixed(__mcpResourceValue_),
        prefixed(__mcpResourceCall_),
        prefixed(__mcpResourceTypedCall_)
)
public macro MCPResource<T>(
    _ template: T,
    name: String? = nil,
    mimeType: String? = nil
) = #externalMacro(module: "SwiftMCPMacros", type: "MCPResourceMacro")

@attached(peer, names: prefixed(__mcpPromptMetadata_), prefixed(__mcpPromptCall_))
public macro MCPPrompt(description: String? = nil) = #externalMacro(module: "SwiftMCPMacros", type: "MCPPromptMacro")

/// Declares an MCP event type (`events/list`).
///
/// Apply to a function: its parameters describe the filter a subscriber may pass
/// (`inputSchema`) and its return type the delivered payload (`payloadSchema`).
/// The event name defaults to the function name; pass `name:` for a dotted wire
/// name such as `"ci.failed"`. `delivery` optionally restricts the supported
/// modes (`"poll"`, `"push"`, `"webhook"`).
@attached(peer, names: prefixed(__mcpEventMetadata_))
public macro MCPEvent(
    name: String? = nil,
    description: String? = nil,
    delivery: [String]? = nil
) = #externalMacro(module: "SwiftMCPMacros", type: "MCPEventMacro")

/// Marks an extension as contributing tools, resources, and/or prompts to a
/// `@MCPServer` type.
///
/// Generates a nested namespace enum on the extended type with the supplied
/// name. The enum exposes (depending on which kinds the extension contains):
///  - `static let toolMetadata: [MCPToolMetadata]` and a typed
///    `static func callTool(_:on:arguments:)` dispatcher.
///  - `static let resourceMetadata: [MCPResourceMetadata]` and a typed
///    `static func callResource(_:on:arguments:requestedUri:overrideMimeType:)`
///    dispatcher, plus `static func callResourceTyped(_:on:arguments:)`, which returns
///    the function's own result.
///  - `static let promptMetadata: [MCPPromptMetadata]` and a typed
///    `static func callPrompt(_:on:arguments:)` dispatcher.
///  - `static func register(in: <ServerType>)` — installs this extension on
///    a specific server instance.
///
/// Inside `@MCPExtension`-annotated extensions, the regular `@MCPTool`,
/// `@MCPResource`, and `@MCPPrompt` macros automatically detect extension
/// context and emit only the typed wrapper (no stored metadata `let`,
/// which Swift disallows in extensions). `@MCPExtension` regenerates the
/// metadata at the extension level.
///
/// Use:
/// ```swift
/// @MCPExtension("Calendar")
/// extension MyServer {
///     /// List all events.
///     @MCPTool
///     func listEvents() async -> [Event] { ... }
///
///     @MCPResource("calendar://events/{id}")
///     func event(id: String) -> String { ... }
///
///     @MCPPrompt
///     func summary() -> String { ... }
/// }
///
/// // At startup:
/// let server = MyServer()
/// MyServer.Calendar.register(in: server)
/// ```
@attached(member, names: arbitrary)
public macro MCPExtension(_ name: String? = nil) = #externalMacro(module: "SwiftMCPMacros", type: "MCPExtensionMacro")
