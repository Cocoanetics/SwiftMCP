import Foundation
@testable import SwiftMCP

/// Alternatives deliberately overlap after normalization, with a nested union.
struct AlternativeEventPayload: Encodable, Sendable, JSONSchemaTypeConvertible {
    let value: JSONValue

    func encode(to encoder: Encoder) throws { try value.encode(to: encoder) }

    static func jsonSchema(description: String?) -> JSONSchema {
        .oneOf([
            .string(),
            .object(JSONSchema.Object(properties: ["value": .string()], required: ["value"])),
            .oneOf([.array(items: .string()), .number()], title: "Nested", description: nil)
        ], title: "Alternatives", description: description)
    }
}

/// The advertised string disagrees with the encoded array.
struct MismatchedEventPayload: Encodable, Sendable, JSONSchemaTypeConvertible {
    func encode(to encoder: Encoder) throws { try ["unexpected"].encode(to: encoder) }
    static func jsonSchema(description: String?) -> JSONSchema { .string(description: description) }
}

@MCPServer(name: "PayloadContractServer", version: "1.0")
actor PayloadContractServer {
    nonisolated let eventLog: any MCPEventLog

    init(log: any MCPEventLog = MCPRingBufferEventLog()) { eventLog = log }

    @MCPEvent
    func scalar() -> String { "" }

    @MCPEvent
    func array() -> [String] { [] }

    @MCPEvent
    func object() -> BuildOutcome { BuildOutcome(project: "", success: true) }

    @MCPEvent
    func empty() {}

    @MCPEvent
    func optional() -> String? { nil }

    @MCPEvent
    func alternative() -> AlternativeEventPayload { AlternativeEventPayload(value: .string("")) }

    @MCPEvent
    func mismatch() -> MismatchedEventPayload { MismatchedEventPayload() }
}

/// Decode raw legacy data, avoiding the normalizing public initializer/encoder.
func legacyEventOccurrence(_ data: JSONValue, name: String = "scalar") throws -> MCPEventOccurrence {
    try JSONValue.object([
        "eventId": .string("legacy"), "name": .string(name), "timestamp": .string("2027-01-15T08:00:00Z"),
        "data": data, "cursor": .string("end"), "_meta": .object(["source": .string("legacy")])
    ]).decoded(MCPEventOccurrence.self)
}

/// Returns decoded legacy records directly, bypassing the default ring buffer.
struct PayloadReplayLog: MCPEventLog {
    let occurrence: MCPEventOccurrence

    func append(_ occurrence: MCPEventOccurrence, attributes: JSONValue, at date: Date) async throws -> String {
        "end"
    }

    func head(name: String) async throws -> String { "end" }

    func read(
        name: String, after cursor: String?, maxAge: TimeInterval?, limit: Int, now: Date
    ) async throws -> MCPEventLogPage {
        MCPEventLogPage(
            events: cursor == "start"
                ? [MCPEventLogRecord(occurrence: occurrence, attributes: .object([:]), date: now)] : [],
            nextCursor: "end", truncated: false, hasMore: false
        )
    }
}
