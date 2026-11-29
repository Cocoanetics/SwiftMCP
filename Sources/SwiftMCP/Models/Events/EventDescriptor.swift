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

    private var usesNormalizedPayloadSchema = false
    // JSONSchema decodes both oneOf and anyOf as .oneOf, so retain wire semantics.
    private var decodedPayloadSchema: JSONValue?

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

    init(
        name: String,
        description: String?,
        inputSchema: JSONSchema?,
        normalizedPayloadSchema: JSONSchema,
        delivery: [String]?
    ) {
        self.init(
            name: name, description: description, inputSchema: inputSchema,
            payloadSchema: normalizedPayloadSchema, delivery: delivery
        )
        usesNormalizedPayloadSchema = true
    }

    private enum CodingKeys: String, CodingKey {
        case name, description, inputSchema, payloadSchema, delivery
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decode(String.self, forKey: .name)
        description = try container.decodeIfPresent(String.self, forKey: .description)
        inputSchema = try container.decodeIfPresent(JSONSchema.self, forKey: .inputSchema)
        payloadSchema = try container.decodeIfPresent(JSONSchema.self, forKey: .payloadSchema)
        delivery = try container.decodeIfPresent([String].self, forKey: .delivery)
        decodedPayloadSchema = try container.decodeIfPresent(JSONValue.self, forKey: .payloadSchema)
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        // Compare the public model, independently of its encoding provenance.
        lhs.name == rhs.name && lhs.description == rhs.description
            && lhs.inputSchema == rhs.inputSchema && lhs.payloadSchema == rhs.payloadSchema
            && lhs.delivery == rhs.delivery
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(name, forKey: .name)
        try container.encodeIfPresent(description, forKey: .description)
        try container.encodeIfPresent(inputSchema, forKey: .inputSchema)
        if let decodedPayloadSchema {
            try container.encode(decodedPayloadSchema, forKey: .payloadSchema)
        } else if usesNormalizedPayloadSchema, let payloadSchema {
            try container.encode(MCPEventPayload.encodedSchema(payloadSchema), forKey: .payloadSchema)
        } else {
            try container.encodeIfPresent(payloadSchema, forKey: .payloadSchema)
        }
        try container.encodeIfPresent(delivery, forKey: .delivery)
    }
}
