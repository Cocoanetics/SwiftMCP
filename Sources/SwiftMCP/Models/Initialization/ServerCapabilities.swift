//
//  defines.swift
//  SwiftMCP
//
//  Created by Oliver Drobnik on 03.04.25.
//

import Foundation

/// Represents the capabilities of an MCP server.
///
/// This struct defines the various capabilities that an MCP server can support,
/// including experimental features, logging, completions, prompts, resources, and tools.
/// These capabilities are communicated to clients during initialization to inform them
/// about what functionalities are available on the server.
public struct ServerCapabilities: Codable, Sendable {
    /// Experimental, non-standard capabilities that the server supports.
    public var experimental: JSONDictionary = [:]

    /// Present if the server supports sending log messages to the client.
    public var logging: LoggingCapabilities?

    /// Present if the server supports argument autocompletion suggestions.
    public var completions: JSONValue?

    /// Present if the server offers any prompt templates.
    public var prompts: PromptsCapabilities?

    /// Present if the server offers any resources to read.
    public var resources: ResourcesCapabilities?

    /// Present if the server offers any tools to call.
    public var tools: ToolsCapabilities?

    /// Present as an empty object when the server offers MCP Events.
    public var events: JSONDictionary?

    /// Negotiated protocol extensions the server supports, keyed by their
    /// `io.modelcontextprotocol/...` identifier (e.g. tasks, ui). The open-ended
    /// negotiation seam introduced for the modern era; omitted when the server
    /// declares no extensions.
    public var extensions: JSONDictionary?

    /// Capabilities related to prompt templates.
    public struct PromptsCapabilities: Codable, Sendable {
        /// Whether this server supports notifications for changes to the prompt list.
        public var listChanged: Bool?

        public init(listChanged: Bool? = nil) {
            self.listChanged = listChanged
        }
    }

    /// Capabilities related to resources.
    public struct ResourcesCapabilities: Codable, Sendable {
        /// Whether this server supports subscribing to resource updates.
        public var subscribe: Bool?

        /// Whether this server supports notifications for changes to the resource list.
        public var listChanged: Bool?

        public init(subscribe: Bool? = nil, listChanged: Bool? = nil) {
            self.subscribe = subscribe
            self.listChanged = listChanged
        }
    }

    /// Capabilities related to tools.
    public struct ToolsCapabilities: Codable, Sendable {
        /// Whether this server supports notifications for changes to the tool list.
        public var listChanged: Bool?

        public init(listChanged: Bool? = nil) {
            self.listChanged = listChanged
        }
    }

    /// Capabilities related to logging.
    public struct LoggingCapabilities: Codable, Sendable {
        /// Whether this server supports logging functionality.
        public var enabled: Bool

        public init(enabled: Bool = true) {
            self.enabled = enabled
        }

        /// The spec declares `logging` as an empty object — its *presence* is the
        /// capability, and `enabled` is a SwiftMCP extension. Requiring the key
        /// made `initialize` fail outright against any compliant server that
        /// advertises `"logging": {}`, which is the common case.
        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        }
    }

    public init(
        experimental: JSONDictionary = [:],
        logging: LoggingCapabilities? = nil,
        completions: JSONValue? = nil,
        prompts: PromptsCapabilities? = nil,
        resources: ResourcesCapabilities? = nil,
        tools: ToolsCapabilities? = nil,
        events: JSONDictionary? = nil,
        extensions: JSONDictionary? = nil
    ) {
        self.experimental = experimental
        self.logging = logging
        self.completions = completions
        self.prompts = prompts
        self.resources = resources
        self.tools = tools
        self.events = events
        self.extensions = extensions
    }

    private enum CodingKeys: String, CodingKey {
        case experimental
        case logging
        case completions
        case prompts
        case resources
        case tools
        case events
        case extensions
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        experimental = try container.decodeIfPresent(JSONDictionary.self, forKey: .experimental) ?? [:]
        logging = try container.decodeIfPresent(LoggingCapabilities.self, forKey: .logging)
        completions = try container.decodeIfPresent(JSONValue.self, forKey: .completions)
        prompts = try container.decodeIfPresent(PromptsCapabilities.self, forKey: .prompts)
        resources = try container.decodeIfPresent(ResourcesCapabilities.self, forKey: .resources)
        tools = try container.decodeIfPresent(ToolsCapabilities.self, forKey: .tools)
        events = try container.decodeIfPresent(JSONDictionary.self, forKey: .events)
        extensions = try container.decodeIfPresent(JSONDictionary.self, forKey: .extensions)
    }
}
