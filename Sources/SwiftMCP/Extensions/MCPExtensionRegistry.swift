//
//  MCPExtensionContribution.swift
//  SwiftMCP
//
//  Per-instance contribution from a `@MCPExtension(_)`-annotated extension.
//  Carries metadata + dispatchers for tools, resources, and prompts. Each
//  `@MCPServer` type stores a private array of these on every instance;
//  `MyServer.<Name>.register(in: server)` appends to it. No global state.
//

import Foundation

/// One block of MCP capabilities contributed by a `@MCPExtension`.
///
/// Each kind (tool, resource, prompt) has its own metadata array and an
/// unbound static-function dispatcher. The dispatchers capture nothing —
/// `register(in:)` passes them by reference, so there's no retain cycle
/// between the server and its installed extensions.
///
/// The dispatchers are `@Sendable` (capture-free static-function references) and
/// every stored metadata type is `Sendable`, so a contribution is itself
/// `Sendable`. That lets a value-type (`struct`) `@MCPServer` — whose only
/// injected storage is an array of these — stay trivially `Sendable`.
public struct MCPExtensionContribution<Server>: Sendable {
    public typealias ToolDispatcher = @Sendable (String, Server, JSONDictionary) async throws -> Encodable & Sendable
    public typealias ResourceDispatcher = @Sendable (
        String, Server, JSONDictionary, URL, String?
    ) async throws -> [MCPResourceContent]
    /// Calls a resource function by name and returns its own result, not serialized.
    /// The arguments already contain the default values.
    public typealias TypedResourceDispatcher = @Sendable (String, Server, JSONDictionary) async throws -> any Sendable
    public typealias PromptDispatcher = @Sendable (String, Server, JSONDictionary) async throws -> [PromptMessage]

    public let toolMetadata: [MCPToolMetadata]
    public let toolDispatcher: ToolDispatcher?

    public let resourceMetadata: [MCPResourceMetadata]
    public let resourceDispatcher: ResourceDispatcher?

    /// Serves ``MCPResourceProviding/callResourceTyped(_:arguments:)`` for the resources of
    /// this contribution. Without it that call throws
    /// ``MCPTypedResourceError/dispatchUnavailable(resource:)`` for them.
    public let typedResourceDispatcher: TypedResourceDispatcher?

    public let promptMetadata: [MCPPromptMetadata]
    public let promptDispatcher: PromptDispatcher?

    /// Events declared by the extension. Events have no dispatcher: `events/list`
    /// only needs their metadata.
    public let eventMetadata: [MCPEventMetadata]

    /// Creates a contribution whose resources have no typed dispatcher.
    public init(
        toolMetadata: [MCPToolMetadata] = [],
        toolDispatcher: ToolDispatcher? = nil,
        resourceMetadata: [MCPResourceMetadata] = [],
        resourceDispatcher: ResourceDispatcher? = nil,
        promptMetadata: [MCPPromptMetadata] = [],
        promptDispatcher: PromptDispatcher? = nil,
        eventMetadata: [MCPEventMetadata] = []
    ) {
        self.toolMetadata = toolMetadata
        self.toolDispatcher = toolDispatcher
        self.resourceMetadata = resourceMetadata
        self.resourceDispatcher = resourceDispatcher
        self.typedResourceDispatcher = nil
        self.promptMetadata = promptMetadata
        self.promptDispatcher = promptDispatcher
        self.eventMetadata = eventMetadata
    }

    /// Creates a contribution whose resources can also be called for their own result.
    public init(
        toolMetadata: [MCPToolMetadata] = [],
        toolDispatcher: ToolDispatcher? = nil,
        resourceMetadata: [MCPResourceMetadata] = [],
        resourceDispatcher: ResourceDispatcher? = nil,
        typedResourceDispatcher: @escaping TypedResourceDispatcher,
        promptMetadata: [MCPPromptMetadata] = [],
        promptDispatcher: PromptDispatcher? = nil,
        eventMetadata: [MCPEventMetadata] = []
    ) {
        self.toolMetadata = toolMetadata
        self.toolDispatcher = toolDispatcher
        self.resourceMetadata = resourceMetadata
        self.resourceDispatcher = resourceDispatcher
        self.typedResourceDispatcher = typedResourceDispatcher
        self.promptMetadata = promptMetadata
        self.promptDispatcher = promptDispatcher
        self.eventMetadata = eventMetadata
    }
}
