//
//  EventDescriptor.swift
//  SwiftMCP
//

import Foundation

/// Describes one event type a server can deliver to subscribers.
public struct EventDescriptor: Codable, Sendable, Equatable {
    /// Programmatic event type name.
    public let name: String

    /// Human-readable description.
    public let description: String?

    /// JSON Schema of the filter a subscriber may pass to narrow the event stream.
    public let inputSchema: JSONSchema?

    /// JSON Schema of the delivered event payload.
    public let payloadSchema: JSONSchema?

    /// Supported delivery modes: a non-empty subset of `"poll"`, `"push"`, `"webhook"`.
    public let delivery: [String]?

    public init(
        name: String,
        description: String? = nil,
        inputSchema: JSONSchema? = nil,
        payloadSchema: JSONSchema? = nil,
        delivery: [String]? = nil
    ) {
        self.name = name
        self.description = description
        self.inputSchema = inputSchema
        self.payloadSchema = payloadSchema
        self.delivery = delivery
    }

    private enum CodingKeys: String, CodingKey {
        case name, description, inputSchema, payloadSchema, delivery
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(name, forKey: .name)
        try container.encodeIfPresent(description, forKey: .description)
        try container.encodeIfPresent(inputSchema, forKey: .inputSchema)
        if let payloadSchema {
            try container.encode(MCPEventPayload.encodedSchema(payloadSchema), forKey: .payloadSchema)
        }
        try container.encodeIfPresent(delivery, forKey: .delivery)
    }
}
