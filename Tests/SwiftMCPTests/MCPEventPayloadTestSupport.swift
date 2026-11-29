import Foundation
import Testing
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

    #if Server
    nonisolated let eventDeliveryConfiguration: MCPEventDeliveryConfiguration
    init(log: any MCPEventLog = MCPRingBufferEventLog(), configuration: MCPEventDeliveryConfiguration = .init()) {
        eventLog = log
        eventDeliveryConfiguration = configuration
    }
    #else
    init(log: any MCPEventLog = MCPRingBufferEventLog()) { eventLog = log }
    #endif

    @MCPEvent
    func scalar(value: String? = nil) -> String { "" }

    @MCPEvent
    func integer(value: Int? = nil) -> Int { 0 }

    @MCPEvent
    func array(items: [String]? = nil) -> [String] { [] }

    @MCPEvent
    func objects() -> [BuildOutcome] { [] }

    @MCPEvent
    func valueObject() -> EventValueObject { EventValueObject(value: "") }

    @MCPEvent
    func itemsObject() -> EventItemsObject { EventItemsObject(items: []) }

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

@Schema
struct EventValueObject: Codable, Sendable, Equatable {
    let value: String
}

@Schema
struct EventItemsObject: Codable, Sendable, Equatable {
    let items: [String]
}

/// Shared declared Swift types and exact wire expectations across every delivery mode.
enum EventPayloadFixture: String, CaseIterable, Sendable {
    case scalar, integer, array, objects, empty, object, valueObject, itemsObject

    var expected: JSONValue {
        switch self {
        case .scalar, .valueObject: .object(["value": .string("hello")])
        case .integer: .object(["value": .integer(42)])
        case .array, .itemsObject: .object(["items": .array([.string("a"), .string("b")])])
        case .objects: .object(["items": .array([Self.outcome])])
        case .empty: .object([:])
        case .object: Self.outcome
        }
    }

    private static var outcome: JSONValue { .object(["project": .string("A"), "success": .bool(true)]) }

    func emit(_ server: PayloadContractServer, id: String, attributes: JSONValue? = nil) async throws {
        switch self {
        case .scalar: try await server.emit(rawValue, "hello", eventId: id, attributes: attributes)
        case .integer: try await server.emit(rawValue, 42, eventId: id, attributes: attributes)
        case .array: try await server.emit(rawValue, ["a", "b"], eventId: id, attributes: attributes)
        case .objects:
            try await server.emit(rawValue, [BuildOutcome(project: "A", success: true)], eventId: id)
        case .empty: try await server.emit(rawValue, eventId: id)
        case .object: try await server.emit(rawValue, BuildOutcome(project: "A", success: true), eventId: id)
        case .valueObject: try await server.emit(rawValue, EventValueObject(value: "hello"), eventId: id)
        case .itemsObject: try await server.emit(rawValue, EventItemsObject(items: ["a", "b"]), eventId: id)
        }
    }

    func check(_ occurrence: MCPEventOccurrence, schema: JSONSchema?) throws {
        #expect(occurrence.name == rawValue)
        #expect(occurrence.data == expected)
        try EventFilterValidator.validate(occurrence.data, against: schema, additionalProperties: .openUnlessForbidden)
        #if Client
        switch self {
        case .scalar: #expect(try occurrence.payload(as: String.self) == "hello")
        case .integer: #expect(try occurrence.payload(as: Int.self) == 42)
        case .array: #expect(try occurrence.payload(as: [String].self) == ["a", "b"])
        case .objects:
            let values = try occurrence.payload(as: [BuildOutcome].self)
            #expect(values.count == 1)
            #expect(values.first?.project == "A")
            #expect(values.first?.success == true)
        case .empty:
            let unit: Void = try occurrence.payload(as: Void.self)
            #expect(unit == ())
        case .object:
            let value = try occurrence.payload(as: BuildOutcome.self)
            #expect(value.project == "A")
            #expect(value.success)
        case .valueObject: #expect(try occurrence.payload(as: EventValueObject.self) == .init(value: "hello"))
        case .itemsObject: #expect(try occurrence.payload(as: EventItemsObject.self) == .init(items: ["a", "b"]))
        }
        #endif
    }
}

/// Read the actual JSON-RPC result, before a typed descriptor can hide wire schema drift.
func rawEventSchemas(_ server: any MCPServer) async throws -> [String: JSONValue] {
    let message = JSONRPCMessage.request(id: 1, method: "events/list", params: .object([
        "_meta": .object([MCPMetaKey.protocolVersion: .string("2026-07-28")])
    ]))
    let response = await RequestContext(message: message).work { _ in await server.handleMessage(message) }
    guard case .response(let data) = response else {
        throw MCPEventEmitError.invalidPayload("events/list did not return a result")
    }
    let events = try #require(data.result?["events"]?.arrayValue)
    return try Dictionary(uniqueKeysWithValues: events.map {
        (try #require($0["name"]?.stringValue), try #require($0["payloadSchema"]))
    })
}

enum EventFilterFixture: String, CaseIterable, Sendable {
    case scalar, integer, array

    var matching: JSONValue {
        switch self {
        case .scalar: .object(["value": .string("hello")])
        case .integer: .object(["value": .double(42.0)])
        case .array: .object(["items": .array([.string("a"), .string("b")])])
        }
    }

    var nonmatching: JSONValue {
        switch self {
        case .scalar: .object(["value": .string("other")])
        case .integer: .object(["value": .integer(7)])
        case .array: .object(["items": .array([.string("other")])])
        }
    }

    static let receivedIDs = ["fallback-match", "override-match", "barrier"]

    func emitSequence(_ server: PayloadContractServer) async throws {
        try await emit(server, match: true, id: "fallback-match")
        try await emit(server, match: false, id: "fallback-miss")
        try await emit(server, match: false, id: "override-match", attributes: matching)
        try await emit(server, match: true, id: "override-miss", attributes: nonmatching)
        try await emit(server, match: true, id: "barrier")
    }

    private func emit(
        _ server: PayloadContractServer, match: Bool, id: String, attributes: JSONValue? = nil
    ) async throws {
        switch self {
        case .scalar: try await server.emit(rawValue, match ? "hello" : "other", eventId: id, attributes: attributes)
        case .integer: try await server.emit(rawValue, match ? 42 : 7, eventId: id, attributes: attributes)
        case .array:
            try await server.emit(rawValue, match ? ["a", "b"] : ["other"], eventId: id, attributes: attributes)
        }
    }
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
