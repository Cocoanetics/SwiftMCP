#if Server
import Foundation
import Testing
@testable import SwiftMCP

extension MCPEventDeliveryTests {
    @Test("The body limit includes scalar wrapper overhead before recording")
    func wrappedBodyLimitIncludesOverhead() async throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let log = MCPRingBufferEventLog()
        let origin = try await log.head(name: "scalar")
        let unwrapped: JSONValue = .object([
            "eventId": .string("boundary"), "name": .string("scalar"),
            "timestamp": .string(ISO8601DateFormatter().string(from: now)), "data": .string("hello"),
            "cursor": .string(origin)
        ])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let oldSize = try encoder.encode(unwrapped).count
        var config = configuration(target: .unused)
        config.now = { now }
        config.maxBodyBytes = oldSize
        let server = PayloadContractServer(log: log, configuration: config)
        await #expect {
            try await server.emit("scalar", "hello", eventId: "boundary")
        } throws: { error in
            guard case MCPEventEmitError.payloadTooLarge(let size) = error else { return false }
            return size == oldSize + 10 // {"value":...} in place of the scalar
        }
        let page = try await server.eventLog.read(name: "scalar", after: origin, maxAge: nil, limit: 10, now: now)
        #expect(page.events.isEmpty)
    }

    @Test("Every declared payload is signed as object data and agrees with poll and the replay log",
          .timeLimit(.minutes(1)))
    func webhookPayloadRoundTrips() async throws {
        let receiver = try LocalWebhookReceiver { _, _ in (200, [:]) }
        defer { receiver.stop() }
        let server = PayloadContractServer(configuration: configuration(target: receiver.target))
        let schemas = try await rawEventSchemas(server)
        for fixture in EventPayloadFixture.allCases {
            let rawSchema = try #require(schemas[fixture.rawValue])
            #expect(rawSchema["type"] == .string("object"))
            let schema = try rawSchema.decoded(JSONSchema.self)
            let origin = try await server.eventLog.head(name: fixture.rawValue)
            let subscription = try await subscribePayload(server, name: fixture.rawValue)
            try await fixture.emit(server, id: fixture.rawValue)
            let request = try #require(receiver.requests.last)
            try WebhookSigner(secret: secret).verify(headers: request.headers, body: request.body)
            let raw = try JSONDecoder().decode(JSONValue.self, from: request.body)
            #expect(raw["data"] == fixture.expected)
            let occurrence = try JSONDecoder().decode(MCPEventOccurrence.self, from: request.body)
            try fixture.check(occurrence, schema: schema)
            #expect(occurrence.eventId == fixture.rawValue)
            #expect(occurrence.meta == nil)
            #expect(request.headers["x-mcp-subscription-id"] == subscription)
            #expect(request.headers["webhook-id"]?.hasPrefix("msg_") == true)
            #expect(request.headers["webhook-id"] != occurrence.eventId)
            let log = try await server.eventLog.read(
                name: fixture.rawValue, after: origin, maxAge: nil, limit: 10, now: Date()
            )
            #expect(log.events.first?.occurrence == occurrence)
            #if Client
            let proxy = MCPServerProxy(config: .stdioHandles(server: server))
            defer { LoopbackTeardown.run { await proxy.disconnect() } }
            await proxy.setEraPreference(.modern)
            await proxy.disableModernTimeouts()
            await proxy.setMeta(["accessToken": .string("alice")])
            try await proxy.connect()
            let page = try await proxy.pollEvents(name: fixture.rawValue, cursor: origin)
            #expect(page.events.first?.data == occurrence.data)
            #expect(page.events.first?.timestamp == occurrence.timestamp)
            #expect(page.cursor == occurrence.cursor)
            #expect(page.events.first?.cursor == nil)
            #endif
        }
        #expect(receiver.requests.count == EventPayloadFixture.allCases.count)
    }

    @Test("Wrapped webhook bodies are signed over captured bytes and reused identically on retry",
          arguments: EventPayloadFixture.allCases)
    func wrappedBodyIsSignedAndReused(_ fixture: EventPayloadFixture) async throws {
        let receiver = try LocalWebhookReceiver { number, _ in (number < 3 ? 503 : 200, [:]) }
        defer { receiver.stop() }
        let server = PayloadContractServer(configuration: configuration(target: receiver.target))
        _ = try await subscribePayload(server, name: fixture.rawValue)
        try await fixture.emit(server, id: "retry")
        let requests = receiver.requests
        #expect(requests.count == 3)
        #expect(Set(requests.map(\.body)).count == 1)
        let schema = try #require(try await rawEventSchemas(server)[fixture.rawValue]).decoded(JSONSchema.self)
        for request in requests {
            try WebhookSigner(secret: secret).verify(headers: request.headers, body: request.body)
            let occurrence = try JSONDecoder().decode(MCPEventOccurrence.self, from: request.body)
            try fixture.check(occurrence, schema: schema)
            #expect(occurrence.eventId == "retry")
            var altered = request.body
            altered.append(0x20)
            #expect(throws: (any Error).self) {
                try WebhookSigner(secret: secret).verify(headers: request.headers, body: altered)
            }
        }
    }

    @Test("Webhook subscriptions match wrapped fallback keys and honor conflicting explicit attributes",
          arguments: EventFilterFixture.allCases)
    func wrappedWebhookFilters(_ fixture: EventFilterFixture) async throws {
        let receiver = try LocalWebhookReceiver { _, _ in (200, [:]) }
        defer { receiver.stop() }
        let server = PayloadContractServer(configuration: configuration(target: receiver.target))
        _ = try await subscribePayload(server, name: fixture.rawValue, arguments: fixture.matching)
        try await fixture.emitSequence(server)
        let occurrences = try receiver.requests.map { request in
            try WebhookSigner(secret: secret).verify(headers: request.headers, body: request.body)
            return try JSONDecoder().decode(MCPEventOccurrence.self, from: request.body)
        }
        #expect(occurrences.map(\.eventId) == EventFilterFixture.receivedIDs)
        #expect(occurrences[1].data == fixture.nonmatching)
    }

    private func subscribePayload(
        _ server: PayloadContractServer, name: String, arguments: JSONValue = .object([:])
    ) async throws -> String {
        var params = try JSONDictionary(encoding: EventsSubscribeParams(
            name: name, arguments: arguments, delivery: EventsWebhookDelivery(url: Self.url, secret: secret)
        ))
        params["_meta"] = .object([MCPMetaKey.protocolVersion: .string("2026-07-28"), "accessToken": .string("alice")])
        let message = JSONRPCMessage.request(id: 1, method: "events/subscribe", params: .object(params))
        let response = await RequestContext(message: message).work { _ in await server.handleMessage(message) }
        guard case .response(let data) = response else {
            throw MCPEventEmitError.invalidPayload("events/subscribe did not return a result")
        }
        return try #require(data.result).decoded(EventsSubscribeResult.self).id
    }
}
#endif
