import Foundation
import Testing
@testable import SwiftMCP

@MCPServer(name: "PollTestServer", version: "1.0")
actor PollTestServer {
    nonisolated var eventPollMaxEvents: Int { 3 }
    #if Server
    nonisolated var eventDeliveryConfiguration: MCPEventDeliveryConfiguration { .verifyingForTests }
    #endif

    /// A build finished.
    ///
    /// - Parameter project: Only builds of this project.
    @MCPEvent(delivery: ["poll"])
    func buildFinished(project: String? = nil) -> String { "" }

    /// A deployment finished.
    @MCPEvent(delivery: ["webhook"])
    func deployed() -> String { "" }

    /// Something needs attention.
    @MCPEvent(delivery: ["poll", "push", "webhook"])
    func alert() -> String { "" }
}

@Suite("MCPEvent: events/poll and the delivery-mode gate")
struct MCPEventPollServerTests {

    private func send(
        _ server: any MCPServer,
        method: String,
        params: JSONDictionary,
        token: String? = "alice",
        version: String = "2026-07-28"
    ) async throws -> JSONRPCMessage {
        var params = params
        var meta: JSONDictionary = [MCPMetaKey.protocolVersion: .string(version)]
        if let token { meta["accessToken"] = .string(token) }
        params["_meta"] = .object(meta)
        let message = JSONRPCMessage.request(id: 1, method: method, params: .object(params))
        return try #require(await RequestContext(message: message).work { _ in
            await server.handleMessage(message)
        })
    }

    private func poll(
        _ server: PollTestServer,
        _ params: EventsPollParams,
        token: String? = "alice"
    ) async throws -> JSONRPCMessage {
        try await send(server, method: "events/poll", params: try JSONDictionary(encoding: params), token: token)
    }

    private func pollResult(_ server: PollTestServer, _ params: EventsPollParams) async throws -> EventsPollResult {
        let response = try await poll(server, params)
        guard case .response(let data) = response, let result = data.result else {
            Issue.record("expected a poll result, got \(response)")
            throw CancellationError()
        }
        return try result.decoded(EventsPollResult.self)
    }

    private func error(_ response: JSONRPCMessage) -> JSONRPCError? {
        guard case .errorResponse(let error) = response else { return nil }
        return error.error
    }

    private func expectUnsupported(_ response: JSONRPCMessage, mode: String) {
        let error = error(response)
        #expect(error?.code == -32026, "\(response)")
        #expect(error?.data?["feature"]?.stringValue == "deliveryMode")
        #expect(error?.data?["value"]?.stringValue == mode)
    }

    @Test("events/poll returns occurrences after the cursor, with a cursor and nextPollMs")
    func pollReturnsOccurrences() async throws {
        let server = PollTestServer()
        let start = try await pollResult(server, EventsPollParams(name: "buildFinished"))
        #expect(start.events.isEmpty)
        let cursor = try #require(start.cursor)
        #expect(start.nextPollMs == 1000)

        try await server.emit("buildFinished", "one", eventId: "e1")
        try await server.emit("buildFinished", "two", eventId: "e2")

        let result = try await pollResult(server, EventsPollParams(name: "buildFinished", cursor: cursor))
        #expect(result.events.map(\.eventId) == ["e1", "e2"])
        #expect(result.events.map(\.data) == [.object(["value": .string("one")]), .object(["value": .string("two")])])
        #expect(result.events.allSatisfy { $0.cursor == nil }, "poll carries the position on the result")
        #expect(result.truncated == false)
        #expect(result.hasMore == false)
        let next = try #require(result.cursor)
        #expect(next != cursor)

        let empty = try await pollResult(server, EventsPollParams(name: "buildFinished", cursor: next))
        #expect(empty.events.isEmpty)
    }

    @Test("Custom logs cannot send unwrapped legacy payloads or records incompatible with the event schema")
    func customLogPayloadsCannotEscapeUnwrapped() async throws {
        for (name, value): (String, JSONValue) in [
            ("scalar", .string("legacy")), ("array", .array([.string("legacy")]))
        ] {
            let legacy = try legacyEventOccurrence(value, name: name)
            let server = PayloadContractServer(log: PayloadReplayLog(occurrence: legacy))
            let response = try await send(server, method: "events/poll", params: try JSONDictionary(
                encoding: EventsPollParams(name: name, cursor: "start")
            ))
            guard case .response(let data) = response, let result = data.result else {
                Issue.record("expected legacy replay, got \(response)")
                continue
            }
            let page = try result.decoded(EventsPollResult.self)
            let occurrence = try #require(page.events.first)
            #expect(occurrence.data == .object([name == "array" ? "items" : "value": value]))
            #expect(occurrence.eventId == legacy.eventId)
            #expect(occurrence.timestamp == legacy.timestamp)
            #expect(occurrence.meta == legacy.meta)
            #expect(occurrence.cursor == nil)
            #expect(page.cursor == "end")
        }
        for value: JSONValue in [.integer(1), .null, .object(["value": .null]), .array([.integer(1)])] {
            let log = PayloadReplayLog(occurrence: try legacyEventOccurrence(value))
            let response = try await send(
                PayloadContractServer(log: log), method: "events/poll",
                params: try JSONDictionary(encoding: EventsPollParams(name: "scalar", cursor: "start"))
            )
            #expect(error(response)?.code == -32603)
        }
    }

    @Test("Poll caps at the server maximum and paginates with hasMore")
    func pagination() async throws {
        let server = PollTestServer()
        let cursor = try #require(try await pollResult(server, EventsPollParams(name: "buildFinished")).cursor)
        for index in 1...5 { try await server.emit("buildFinished", "\(index)", eventId: "e\(index)") }

        let first = try await pollResult(server, EventsPollParams(name: "buildFinished", cursor: cursor, maxEvents: 50))
        #expect(first.events.map(\.eventId) == ["e1", "e2", "e3"])
        #expect(first.hasMore == true)

        let second = try await pollResult(server, EventsPollParams(name: "buildFinished", cursor: first.cursor))
        #expect(second.events.map(\.eventId) == ["e4", "e5"])
        #expect(second.hasMore == false)

        let small = try await pollResult(server, EventsPollParams(name: "buildFinished", cursor: cursor, maxEvents: 1))
        #expect(small.events.map(\.eventId) == ["e1"])
        #expect(small.hasMore == true)
    }

    @Test("Poll applies the filter to the emitted attributes")
    func filter() async throws {
        let server = PollTestServer()
        let cursor = try #require(try await pollResult(server, EventsPollParams(name: "buildFinished")).cursor)
        for (id, project) in [("e1", "A"), ("e2", "B"), ("e3", "A"), ("e4", "B"), ("e5", "A"), ("e6", "A")] {
            try await server.emit("buildFinished", id, eventId: id, attributes: .object(["project": .string(project)]))
        }

        let params = EventsPollParams(
            name: "buildFinished", arguments: .object(["project": .string("A")]), cursor: cursor
        )
        let first = try await pollResult(server, params)
        #expect(first.events.map(\.eventId) == ["e1", "e3", "e5"], "dropped occurrences do not count against the cap")
        #expect(first.hasMore == true)
        let second = try await pollResult(server, EventsPollParams(
            name: "buildFinished", arguments: .object(["project": .string("A")]), cursor: first.cursor
        ))
        #expect(second.events.map(\.eventId) == ["e6"])
        #expect(second.hasMore == false)
    }

    @Test("A foreign cursor is answered with truncated and the retained occurrences")
    func foreignCursor() async throws {
        let server = PollTestServer()
        try await server.emit("buildFinished", "one", eventId: "e1")
        let stale = try await MCPRingBufferEventLog().head(name: "buildFinished")
        let result = try await pollResult(server, EventsPollParams(name: "buildFinished", cursor: stale))
        #expect(result.truncated == true)
        #expect(result.events.map(\.eventId) == ["e1"])
    }

    @Test("Poll on a webhook-only event is -32026 for the poll mode")
    func pollOnWebhookOnlyEvent() async throws {
        let response = try await poll(PollTestServer(), EventsPollParams(name: "deployed"))
        expectUnsupported(response, mode: "poll")
    }

    @Test("Poll rejects anonymous callers, bad params and legacy revisions")
    func pollRejections() async throws {
        let server = PollTestServer()
        #expect(error(try await poll(server, EventsPollParams(name: "buildFinished"), token: nil))?.code == -32600)
        #expect(error(try await poll(server, EventsPollParams(name: "missing")))?.code == -32602)
        #expect(error(try await poll(server, EventsPollParams(
            name: "buildFinished", arguments: .object(["nope": .string("x")])
        )))?.code == -32602)
        #expect(error(try await poll(server, EventsPollParams(name: "buildFinished", maxEvents: 0)))?.code == -32602)
        let legacy = try await send(
            server, method: "events/poll",
            params: try JSONDictionary(encoding: EventsPollParams(name: "buildFinished")),
            version: "2025-06-18"
        )
        #expect(error(legacy)?.code == -32601)
    }

    @Test("An event listing poll, push and webhook passes the gate for all three")
    func allModesAccepted() async throws {
        let server = PollTestServer()
        let metadata = await server.mcpEventMetadata
        let alert = try #require(metadata.first { $0.name == "alert" })
        for mode in ["poll", "push", "webhook"] {
            #expect(server.validateDeliveryMode(mode, event: alert) == nil, "\(mode)")
        }
        let unrestricted = MCPEventMetadata(name: "any", parameters: [])
        #expect(server.validateDeliveryMode("push", event: unrestricted) == nil)
        let deployed = try #require(metadata.first { $0.name == "deployed" })
        #expect(server.validateDeliveryMode("poll", event: deployed)?.code == -32026)

        let response = try await poll(server, EventsPollParams(name: "alert"))
        #expect(error(response) == nil, "\(response)")
    }

    @Test("events/stream checks the push mode")
    func streamGate() async throws {
        let server = PollTestServer()
        let params = try JSONDictionary(encoding: EventsStreamParams(name: "buildFinished"))
        expectUnsupported(try await send(server, method: "events/stream", params: params), mode: "push")
    }

    #if Server
    private func subscribeParams(name: String, mode: String = "webhook") throws -> JSONDictionary {
        try JSONDictionary(encoding: EventsSubscribeParams(
            name: name,
            delivery: EventsWebhookDelivery(
                mode: mode, url: "https://example.com/hook", secret: WebhookSigner.generateSecret()
            )
        ))
    }

    @Test("Subscribe on a poll-only event, or with a non-webhook mode, is -32026")
    func subscribeGate() async throws {
        let server = PollTestServer()
        let pollOnly = try await send(
            server, method: "events/subscribe", params: try subscribeParams(name: "buildFinished")
        )
        expectUnsupported(pollOnly, mode: "webhook")

        let pushMode = try await send(
            server, method: "events/subscribe", params: try subscribeParams(name: "alert", mode: "push")
        )
        expectUnsupported(pushMode, mode: "push")

        let webhook = try await send(server, method: "events/subscribe", params: try subscribeParams(name: "alert"))
        #expect(error(webhook) == nil, "\(webhook)")
    }
    #endif
}

#if Server
/// Wraps a ring buffer but hands out a long cursor from `append`, like a durable
/// log with verbose positions.
private actor LongCursorEventLog: MCPEventLog {
    let inner = MCPRingBufferEventLog()

    func append(_ occurrence: MCPEventOccurrence, attributes: JSONValue, at date: Date) async throws -> String {
        _ = try await inner.append(occurrence, attributes: attributes, at: date)
        return String(repeating: "c", count: 4096)
    }

    func read(
        name: String, after cursor: String?, maxAge: TimeInterval?, limit: Int, now: Date
    ) async throws -> MCPEventLogPage {
        try await inner.read(name: name, after: cursor, maxAge: maxAge, limit: limit, now: now)
    }

    func head(name: String) async throws -> String {
        try await inner.head(name: name)
    }
}

/// Counts webhook POSTs.
private struct CountingWebhookTransport: MCPWebhookTransport {
    let posts = HTTPTransportBox<Int>(0)

    func post(
        url: URL, headers: [String: String], body: Data, timeout: TimeInterval
    ) async throws -> MCPWebhookResponse {
        posts.modify { $0 += 1 }
        return MCPWebhookResponse(statusCode: 200)
    }
}

@MCPServer(name: "BodyLimitTestServer", version: "1.0")
actor BodyLimitTestServer {
    let log: any MCPEventLog
    let store = MCPInMemoryEventSubscriptionStore()
    let configuration: MCPEventDeliveryConfiguration

    init(log: any MCPEventLog, transport: any MCPWebhookTransport) {
        self.log = log
        self.configuration = MCPEventDeliveryConfiguration(
            resolver: { _ in ["93.184.216.34"] }, transport: transport, maxBodyBytes: 1024
        )
    }

    nonisolated var eventLog: any MCPEventLog { log }
    nonisolated var eventSubscriptionStore: any MCPEventSubscriptionStore { store }
    nonisolated var eventDeliveryConfiguration: MCPEventDeliveryConfiguration { configuration }

    /// Something changed.
    @MCPEvent(delivery: ["poll", "webhook"])
    func changed() -> String { "" }
}

@Suite("MCPEvent: emit body limit")
struct MCPEventEmitBodyLimitTests {
    @Test("The body limit applies to the final webhook body, cursor included")
    func limitIncludesAssignedCursor() async throws {
        let transport = CountingWebhookTransport()
        let server = BodyLimitTestServer(log: LongCursorEventLog(), transport: transport)
        _ = try await server.store.upsert(MCPEventSubscription(
            principal: "p", name: "changed", arguments: .object([:]),
            url: "https://hooks.example.com/hook", secret: WebhookSigner.generateSecret(),
            expiresAt: Date().addingTimeInterval(3600)
        ), now: Date())

        // Small enough on its own, too large once the 4 KiB cursor is added.
        await #expect {
            try await server.emit("changed", "small")
        } throws: { error in
            guard case MCPEventEmitError.payloadTooLarge(let size) = error else { return false }
            return size > 1024
        }
        #expect(transport.posts.value == 0, "no oversized body reaches a webhook")
    }

    @Test("A payload over the limit is refused before it is recorded")
    func oversizedPayloadIsNotRecorded() async throws {
        let log = MCPRingBufferEventLog()
        let server = BodyLimitTestServer(log: log, transport: CountingWebhookTransport())
        let origin = try await log.head(name: "changed")
        await #expect(throws: MCPEventEmitError.self) {
            try await server.emit("changed", String(repeating: "x", count: 2048))
        }
        let page = try await log.read(name: "changed", after: origin, maxAge: nil, limit: 10, now: Date())
        #expect(page.events.isEmpty)
    }
}
#endif
