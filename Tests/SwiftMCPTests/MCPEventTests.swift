import Foundation
import Testing
@testable import SwiftMCP

@MCPServer(name: "EventTestServer", version: "1.0")
actor EventTestServer {
    /// A build finished.
    ///
    /// - Parameter project: Only builds of this project.
    /// - Returns: The build outcome.
    @MCPEvent(delivery: ["push", "webhook"])
    func buildFinished(project: String? = nil) -> BuildOutcome { BuildOutcome(project: "", success: true) }

    /// Does nothing.
    @MCPTool
    func noop() {}

    /// A heartbeat.
    @MCPEvent(delivery: EventTestServer.modes)
    func heartbeat() -> String { "" }

    static let modes = ["poll"]
}

@Schema
struct BuildOutcome: Sendable, Codable {
    let project: String
    let success: Bool
}

@MCPServer(name: "ExtensionEventServer", version: "1.0")
actor ExtensionEventServer {}

@MCPExtension("Alerts")
extension ExtensionEventServer {
    /// Something is wrong.
    @MCPEvent
    func alert(severity: String) -> BuildOutcome { BuildOutcome(project: "", success: false) }
}

@Suite("MCPEvent: events/list and capability")
struct MCPEventTests {

    private func send(_ server: any MCPServer, method: String, version: String?) async throws -> JSONRPCMessage {
        var params: JSONDictionary = [:]
        if let version {
            params["_meta"] = .object([MCPMetaKey.protocolVersion: .string(version)])
        }
        let message = JSONRPCMessage.request(id: 1, method: method, params: .object(params))
        return try #require(await RequestContext(message: message).work { _ in
            await server.handleMessage(message)
        })
    }

    @Test("events/list returns the declared event on the modern revision")
    func modernList() async throws {
        let response = try await send(EventTestServer(), method: "events/list", version: "2026-07-28")
        guard case .response(let data) = response, let result = data.result else {
            Issue.record("expected a result, got \(response)")
            return
        }
        let list = try result.decoded(EventsListResult.self)
        #expect(list.events.count == 2)
        let heartbeat = try #require(list.events.first { $0.name == "heartbeat" })
        #expect(heartbeat.delivery == ["poll"])
        #expect(heartbeat.payloadSchema != nil)
        let event = try #require(list.events.first { $0.name == "buildFinished" })
        #expect(event.name == "buildFinished")
        #expect(event.description == "A build finished.")
        #expect(event.delivery == ["push", "webhook"])
        #expect(event.inputSchema != nil)
        #expect(event.payloadSchema != nil)
    }

    @Test("events/list is -32601 on a legacy revision")
    func legacyList() async throws {
        for version in [nil, "2025-11-25"] as [String?] {
            let response = try await send(EventTestServer(), method: "events/list", version: version)
            guard case .errorResponse(let error) = response else {
                Issue.record("expected an error for \(version ?? "no version")")
                continue
            }
            #expect(error.error.code == -32601)
        }
    }

    @Test("Events extension capability is advertised only when events are declared")
    func capability() async throws {
        let withEvents = await EventTestServer().buildServerCapabilities()
        #expect(withEvents.events == [:])
        #expect(withEvents.extensions?[MCPEventsExtension.identifier] != nil)

        let without = await Calculator().buildServerCapabilities()
        #expect(without.events == nil)
        #expect(without.extensions?[MCPEventsExtension.identifier] == nil)
    }

    @Test("A legacy initialize response does not advertise the events extension")
    func legacyInitializeOmitsEvents() async throws {
        let response = await EventTestServer().createInitializeResponse(id: 1, protocolVersion: "2025-11-25")
        guard case .response(let data) = response, let result = data.result else {
            Issue.record("expected a result")
            return
        }
        let capabilities = try #require(result["capabilities"])
        #expect(capabilities["events"] == nil)
        #expect(capabilities["extensions"]?[MCPEventsExtension.identifier] == nil)
    }

    @Test("Discover advertises top-level Events alongside the modern extension")
    func discoverEvents() async throws {
        for server: any MCPServer in [EventTestServer(), Calculator()] {
            let response = try await send(server, method: "server/discover", version: "2026-07-28")
            guard case .response(let data) = response, let result = data.result else {
                Issue.record("expected discovery result, got \(response)")
                continue
            }
            let declaresEvents = await server.serverDeclaresEvents()
            #expect(result["capabilities"]?["events"] == (declaresEvents ? .object([:]) : nil))
            let decoded = try result.decoded(DiscoverResult.self)
            #expect(decoded.capabilities.events == (declaresEvents ? [:] : nil))
            #expect((decoded.capabilities.extensions?[MCPEventsExtension.identifier] != nil) == declaresEvents)
        }
    }

    @Test("Top-level Events capability round-trips as an empty object and is optional")
    func eventsCapabilityCodable() throws {
        let capabilities = ServerCapabilities(events: [:])
        let encoded = try JSONValue(encoding: capabilities)
        #expect(encoded["events"] == .object([:]))
        let decoded = try encoded.decoded(ServerCapabilities.self)
        #expect(decoded.events == [:])
        #expect(try JSONValue(encoding: decoded) == encoded)
        let absent = try JSONValue.object([:]).decoded(ServerCapabilities.self)
        #expect(absent.events == nil)
        #expect(try JSONValue(encoding: absent)["events"] == nil)
    }

    @Test("Extension-contributed events are listed and advertised")
    func extensionEvents() async throws {
        let server = ExtensionEventServer()
        #expect(await server.buildServerCapabilities().events == nil)
        #expect(await server.buildServerCapabilities().extensions?[MCPEventsExtension.identifier] == nil)

        await ExtensionEventServer.Alerts.register(in: server)
        #expect(await server.buildServerCapabilities().events == [:])
        #expect(await server.buildServerCapabilities().extensions?[MCPEventsExtension.identifier] != nil)
        #expect(await server.mcpEventMetadata.map(\.name) == ["alert"])
    }

    @Test("Every payload schema is an object, with required closed wrappers and empty Void schemas")
    func payloadSchemasAreObjects() throws {
        let types: [Sendable.Type?] = [
            String.self, Int.self, Bool.self, [String].self, BuildOutcome.self, Void.self, nil
        ]
        for type in types {
            let descriptor = MCPEventMetadata(name: "event", parameters: [], returnType: type).descriptor
            let schema = try #require(descriptor.payloadSchema)
            let raw = try JSONValue(encoding: descriptor)
            #expect(raw["payloadSchema"]?["type"] == .string("object"))
            guard case .object(let object, _) = schema else {
                Issue.record("expected an object schema")
                continue
            }
            if type == nil || type == Void.self {
                #expect(object.properties.isEmpty)
                #expect(object.additionalProperties == false)
            } else if type == BuildOutcome.self {
                #expect(object.required.isEmpty, "retain declared object relaxation")
            } else {
                let key = type == [String].self ? "items" : "value"
                #expect(object.required == [key])
                #expect(object.additionalProperties == false)
                #expect(throws: EventFilterValidationError.self) {
                    try EventFilterValidator.validate(.object([:]), against: schema)
                }
            }
        }
    }

    @Test("Alternative roots encode branch-wise anyOf, including overlapping and nested alternatives")
    func alternativePayloadSchemasMatchNormalization() async throws {
        let server = PayloadContractServer()
        let descriptor = try #require(await server.mcpEventMetadata.first { $0.name == "alternative" }).descriptor
        let raw = try JSONValue(encoding: descriptor)
        let schema = try #require(raw["payloadSchema"])
        #expect(schema["type"] == .string("object"))
        #expect(schema["oneOf"] == nil)
        let alternatives = try #require(schema["anyOf"]?.arrayValue)
        #expect(alternatives.count == 3)
        #expect(alternatives[0]["required"] == .array([.string("value")]))
        #expect(alternatives[0]["additionalProperties"] == .bool(false))
        #expect(alternatives[1]["properties"]?["value"]?["type"] == .string("string"))
        #expect(alternatives[2]["type"] == .string("object"))
        #expect(alternatives[2]["oneOf"] == nil)
        let nested = try #require(alternatives[2]["anyOf"]?.arrayValue)
        #expect(nested[0]["properties"]?["items"]?["type"] == .string("array"))
        #expect(nested[0]["required"] == .array([.string("items")]))
        #expect(nested[1]["properties"]?["value"]?["type"] == .string("number"))
        #expect(try raw.decoded(EventDescriptor.self) == descriptor)

        let values: [(JSONValue, JSONValue)] = [
            (.string("same"), .object(["value": .string("same")])),
            (.object(["value": .string("same")]), .object(["value": .string("same")])),
            (.array([.string("a")]), .object(["items": .array([.string("a")])])),
            (.integer(3), .object(["value": .integer(3)]))
        ]
        for (value, expected) in values {
            let occurrence = try await server.makeEventOccurrence(
                "alternative", AlternativeEventPayload(value: value), eventId: "id", now: Date()
            )
            #expect(occurrence.data == expected)
            try EventFilterValidator.validate(
                occurrence.data, against: descriptor.payloadSchema, additionalProperties: .openUnlessForbidden
            )
        }
        #expect(throws: EventFilterValidationError.self) {
            try EventFilterValidator.validate(
                .object(["items": .array([]), "extra": .bool(true)]),
                against: MCPEventMetadata(name: "array", parameters: [], returnType: [String].self)
                    .descriptor.payloadSchema,
                additionalProperties: .openUnlessForbidden
            )
        }
    }

    @Test("Null and custom Encodable schema mismatches are refused before recording; filters still omit null")
    func nullablePayloadIsRejectedWithoutRecording() async throws {
        let server = PayloadContractServer()
        let origin = try await server.eventLog.head(name: "optional")
        await #expect(throws: MCPEventEmitError.self) { try await server.emit("optional", String?.none) }
        await #expect(throws: MCPEventEmitError.self) { try await server.emit("scalar", JSONValue.null) }
        await #expect(throws: MCPEventEmitError.self) {
            try await server.emit("object", JSONValue.object(["project": .null]))
        }
        await #expect(throws: MCPEventEmitError.self) { try await server.emit("mismatch", MismatchedEventPayload()) }
        #expect(try await server.eventLog.head(name: "optional") == origin)

        let event = try #require(await EventTestServer().mcpEventMetadata.first { $0.name == "buildFinished" })
        try EventFilterValidator.validate(.object(["project": .null]), against: event.descriptor.inputSchema)
    }

    @Test("Constructors and encoders normalize idempotently, but decoding keeps legacy data raw")
    func occurrenceNormalizationIsIdempotent() throws {
        let values: [(JSONValue, JSONValue)] = [
            (.string("s"), .object(["value": .string("s")])),
            (.integer(1), .object(["value": .integer(1)])),
            (.bool(true), .object(["value": .bool(true)])),
            (.array([.string("s")]), .object(["items": .array([.string("s")])])),
            (.object(["value": .string("s")]), .object(["value": .string("s")]))
        ]
        for (value, expected) in values {
            let legacy = try legacyEventOccurrence(value)
            #expect(legacy.data == value)
            let occurrence = MCPEventOccurrence(
                eventId: legacy.eventId, name: legacy.name, timestamp: legacy.timestamp,
                data: value, cursor: legacy.cursor, meta: legacy.meta
            )
            #expect(occurrence.data == expected)
            #expect(try JSONValue(encoding: legacy)["data"] == expected)
            let once = try JSONValue(encoding: occurrence).decoded(MCPEventOccurrence.self)
            let twice = try JSONValue(encoding: once).decoded(MCPEventOccurrence.self)
            #expect(once == occurrence)
            #expect(twice == occurrence)
        }
    }

    @Test("Void emits use an empty object; fallback attributes use normalized data and explicit attributes survive")
    func voidAndNormalizedAttributes() async throws {
        let server = PayloadContractServer()
        let origin = try await server.eventLog.head(name: "empty")
        #if Server
        let outcomes: [MCPEventDeliveryOutcome] = try await server.emit("empty")
        #expect(outcomes.isEmpty)
        #else
        let occurrence: MCPEventOccurrence = try await server.emit("empty")
        #expect(occurrence.data == .object([:]))
        #expect(occurrence.cursor != nil)
        #endif
        try await server.emit("empty", ())
        try await server.emit("scalar", "s")
        try await server.emit("array", ["a"])
        try await server.emit("object", BuildOutcome(project: "A", success: true))
        try await server.emit("scalar", "explicit", attributes: .null)

        let empty = try await server.eventLog.read(name: "empty", after: origin, maxAge: nil, limit: 10, now: Date())
        #expect(empty.events.count == 2)
        #expect(empty.events.allSatisfy { $0.occurrence.data == .object([:]) && $0.attributes == .object([:]) })
        let scalar = try await server.eventLog.read(name: "scalar", after: origin, maxAge: nil, limit: 10, now: Date())
        #expect(scalar.events.first?.attributes == .object(["value": .string("s")]))
        #expect(scalar.events.last?.attributes == .null)
        let array = try await server.eventLog.read(name: "array", after: origin, maxAge: nil, limit: 10, now: Date())
        #expect(array.events.first?.attributes == .object(["items": .array([.string("a")])]))
        let object = try await server.eventLog.read(name: "object", after: origin, maxAge: nil, limit: 10, now: Date())
        #expect(object.events.first?.occurrence.data == .object(["project": .string("A"), "success": .bool(true)]))
        #expect(object.events.first?.attributes == object.events.first?.occurrence.data)
    }
}
