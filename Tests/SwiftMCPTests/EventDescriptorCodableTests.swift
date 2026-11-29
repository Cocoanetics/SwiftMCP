import Foundation
import Testing
@testable import SwiftMCP

@Suite("EventDescriptor schema round trips")
struct EventDescriptorCodableTests {
    @Test("Decoded payload unions preserve their wire semantics", arguments: [
        #"{"oneOf":[{"type":"string"},{"type":"number"}]}"#,
        #"{"oneOf":[{"type":"object"},{"type":"object","properties":{"value":{"type":"string"}}}]}"#,
        #"{"anyOf":[{"type":"string"},{"oneOf":[{"type":"number"},{"type":"boolean"}]}]}"#,
        #"{"type":"object","oneOf":[{"anyOf":[{"type":"object"},{"type":"object"}]}]}"#
    ])
    func decodedPayloadUnionRoundTrip(schemaJSON: String) throws {
        let schema = try JSONDecoder().decode(JSONValue.self, from: Data(schemaJSON.utf8))
        let raw = JSONValue.object([
            "name": .string("external"), "description": .string("External event"),
            "inputSchema": .object(["type": .string("object")]),
            "payloadSchema": schema, "delivery": .array([.string("poll")])
        ])
        let descriptor = try raw.decoded(EventDescriptor.self)
        #expect(descriptor.payloadSchema != nil)
        #expect(try JSONValue(encoding: descriptor) == raw)
    }

    @Test("Publicly constructed payload unions retain JSONSchema encoding")
    func publicPayloadUnionEncoding() throws {
        let schema = JSONSchema.oneOf([.string(), .number()], title: nil, description: nil)
        let descriptor = EventDescriptor(name: "external", payloadSchema: schema)
        let raw = try JSONValue(encoding: descriptor)
        #expect(raw["payloadSchema"] == (try JSONValue(encoding: schema)))
        #expect(raw["payloadSchema"]?["anyOf"] == nil)
        #expect(raw["payloadSchema"]?["type"] == nil)
        #expect(try raw.decoded(EventDescriptor.self) == descriptor)
    }

    @Test("Normalized nested alternatives retain anyOf after decoding")
    func normalizedPayloadUnionRoundTrip() throws {
        let descriptor = MCPEventMetadata(
            name: "normalized", parameters: [], returnType: AlternativeEventPayload.self
        ).descriptor
        let raw = try JSONValue(encoding: descriptor)
        let decoded = try raw.decoded(EventDescriptor.self)
        #expect(decoded == descriptor)
        #expect(raw["payloadSchema"]?["type"] == .string("object"))
        #expect(raw["payloadSchema"]?["anyOf"] != nil)
        #expect(try JSONValue(encoding: decoded) == raw)
    }
}
