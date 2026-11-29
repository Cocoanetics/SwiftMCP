import Foundation

/// The object payload contract shared by event discovery, recording and output.
enum MCPEventPayload {
    /// Uses the encoded shape. Objects (including existing wrappers) pass through.
    static func normalize(_ data: JSONValue) -> JSONValue {
        switch data {
        case .object: return data
        case .array: return .object(["items": data])
        default: return .object(["value": data])
        }
    }

    static func normalizeAndValidate(_ data: JSONValue, against schema: JSONSchema?) throws -> JSONValue {
        guard data != .null else {
            throw MCPEventEmitError.invalidPayload("top-level null is not an event payload")
        }
        let normalized = normalize(data)
        do {
            try EventFilterValidator.validate(normalized, against: schema, additionalProperties: .openUnlessForbidden)
        } catch {
            throw MCPEventEmitError.invalidPayload("\(error)")
        }
        return normalized
    }

    static func schema(for schema: JSONSchema?) -> JSONSchema {
        guard let schema else {
            return .object(JSONSchema.Object(properties: [:], required: [], additionalProperties: false))
        }
        switch schema {
        case .object:
            // Deliberately retain the existing relaxation of declared object fields.
            return schema.withoutRequired
        case .oneOf(let alternatives, let title, let description):
            return .oneOf(alternatives.map { self.schema(for: $0) }, title: title, description: description)
        case .array:
            return wrapper("items", schema: schema.withoutRequired)
        default:
            return wrapper("value", schema: schema)
        }
    }

    private static func wrapper(_ key: String, schema: JSONSchema) -> JSONSchema {
        .object(JSONSchema.Object(properties: [key: schema], required: [key], additionalProperties: false))
    }

    /// JSONSchema stores alternatives as `oneOf`. Normalization can make branches
    /// overlap, so only event payload root alternatives encode as inclusive `anyOf`.
    /// Recurse through alternative roots without changing unions inside properties.
    static func encodedSchema(_ schema: JSONSchema) throws -> JSONValue {
        guard case .oneOf(let alternatives, let title, let description) = schema else {
            return try JSONValue(encoding: schema)
        }
        var result: JSONDictionary = [
            "type": .string("object"),
            "anyOf": .array(try alternatives.map { try encodedSchema($0) })
        ]
        if let title { result["title"] = .string(title) }
        if let description { result["description"] = .string(description) }
        return .object(result)
    }
}
