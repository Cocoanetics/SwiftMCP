#if Server
import Foundation
import Testing
@testable import SwiftMCP

@Suite("MCPEvent: initialized legacy webhook compatibility")
struct MCPEventLegacyTests {
    private let secret = WebhookSigner.generateSecret()

    private func send(
        _ server: SubscribeTestServer, session: Session, method: String, params: JSONDictionary = [:]
    ) async throws -> JSONRPCMessage {
        try await session.work { _ in
            try #require(await server.handleMessage(.request(id: 2, method: method, params: .object(params))))
        }
    }

    private func result(_ response: JSONRPCMessage) throws -> JSONValue {
        guard case .response(let data) = response else {
            Issue.record("expected success, got \(response)")
            throw CancellationError()
        }
        return try #require(data.result)
    }

    private func subscribeParams() throws -> JSONDictionary {
        try JSONDictionary(encoding: EventsSubscribeParams(
            name: "buildFinished", arguments: .object(["project": .string("A")]),
            delivery: EventsWebhookDelivery(url: "https://example.com/hook", secret: secret)
        ))
    }

    private func unsubscribeParams() throws -> JSONDictionary {
        try JSONDictionary(encoding: EventsUnsubscribeParams(
            name: "buildFinished", arguments: .object(["project": .string("A")]),
            delivery: EventsWebhookDelivery(url: "https://example.com/hook")
        ))
    }

    @Test("Opted-in initialized legacy sessions advertise, list, subscribe, refresh and unsubscribe",
          arguments: MCPProtocolVersion.legacySupported)
    func legacyInitializedWebhookLifecycle(version: String) async throws {
        let transport = ChallengeEchoingTransport()
        let store = MCPInMemoryEventSubscriptionStore()
        let server = SubscribeTestServer(
            store: store, allowsLegacyEvents: true,
            configuration: MCPEventDeliveryConfiguration(resolver: { _ in ["93.184.216.34"] }, transport: transport)
        )
        let session = Session(id: UUID())
        await session.setAccessToken("alice")
        let initialized = try #require(try await initializeEventsSession(server, session: session, version: version))
        #expect(initialized["protocolVersion"] == .string(version))
        #expect(initialized["capabilities"]?["events"] == .object([:]))
        #expect(initialized["capabilities"]?["extensions"]?[MCPEventsExtension.identifier] == nil)
        let listed = try result(try await send(server, session: session, method: "events/list"))
        #expect(try listed.decoded(EventsListResult.self).events.count == 2)

        let params = try subscribeParams()
        let first = try result(try await send(server, session: session, method: "events/subscribe", params: params))
            .decoded(EventsSubscribeResult.self)
        let refreshed = try result(try await send(server, session: session, method: "events/subscribe", params: params))
            .decoded(EventsSubscribeResult.self)
        #expect(refreshed.id == first.id)
        #expect(refreshed.deliveryStatus?.active == true)
        #expect(transport.verifications.value == 1)
        let stored = try #require(try await store.subscription(id: first.id, now: Date()))
        #expect(stored.principal == SubscribeTestServer.eventPrincipalDigest("token:alice"))

        _ = try result(try await send(
            server, session: session, method: "events/unsubscribe", params: unsubscribeParams()
        ))
        #expect(try await store.subscription(id: first.id, now: Date()) == nil)
    }

    @Test("An initialize-bound session ID does not authenticate an Events caller")
    func initializedUnauthenticatedSessionCannotSubscribe() async throws {
        let transport = ChallengeEchoingTransport()
        let server = SubscribeTestServer(
            store: MCPInMemoryEventSubscriptionStore(), allowsLegacyEvents: true,
            configuration: MCPEventDeliveryConfiguration(resolver: { _ in ["93.184.216.34"] }, transport: transport)
        )
        let session = Session(id: UUID())
        _ = try await initializeEventsSession(server, session: session)
        await session.work { _ in
            #expect(await MCPTaskPrincipal.current().rawValue == "session:\(session.id.uuidString)")
            #expect(await !server.eventsCallerIsAuthenticated())
        }
        for meta: JSONDictionary in [[:], [
            MCPMetaKey.protocolVersion: .string("2026-07-28"), "accessToken": .string("untrusted")
        ]] {
            for (method, original) in [
                ("events/subscribe", try subscribeParams()), ("events/unsubscribe", try unsubscribeParams())
            ] {
                var params = original
                params["_meta"] = .object(meta)
                let response = try await send(server, session: session, method: method, params: params)
                expectError(response, code: -32600)
            }
        }
        #expect(transport.verifications.value == 0)
        #expect(try await server.store.subscriptions(principal: nil, now: Date()).isEmpty)
    }

    private func expectError(_ response: JSONRPCMessage, code: Int) {
        guard case .errorResponse(let error) = response else {
            Issue.record("expected \(code), got \(response)")
            return
        }
        #expect(error.error.code == code)
    }

    @Test("Opt-out omits Events and rejects all three legacy methods, even with conflicting modern metadata",
          arguments: MCPProtocolVersion.legacySupported)
    func legacyOptOut(version: String) async throws {
        let server = SubscribeTestServer(store: MCPInMemoryEventSubscriptionStore())
        let session = Session(id: UUID())
        await session.setAccessToken("alice")
        let initialized = try #require(try await initializeEventsSession(server, session: session, version: version))
        #expect(initialized["capabilities"]?["events"] == nil)
        for meta: JSONDictionary in [[:], [MCPMetaKey.protocolVersion: .string("2026-07-28")]] {
            for (method, original) in [
                ("events/list", [:]), ("events/subscribe", try subscribeParams()),
                ("events/unsubscribe", try unsubscribeParams())
            ] {
                var params = original
                params["_meta"] = .object(meta)
                expectError(try await send(server, session: session, method: method, params: params), code: -32601)
            }
        }
    }

    @Test("Opt-in keeps legacy poll and stream unavailable, even with conflicting modern metadata")
    func legacyPollAndStreamRemainUnavailable() async throws {
        let server = SubscribeTestServer(store: MCPInMemoryEventSubscriptionStore(), allowsLegacyEvents: true)
        let session = Session(id: UUID())
        await session.setAccessToken("alice")
        _ = try await initializeEventsSession(server, session: session)
        for meta: JSONDictionary in [[:], [MCPMetaKey.protocolVersion: .string("2026-07-28")]] {
            for method in ["events/poll", "events/stream"] {
                let params: JSONDictionary = ["name": .string("heartbeat"), "_meta": .object(meta)]
                expectError(try await send(server, session: session, method: method, params: params), code: -32601)
            }
        }
    }

    @Test("Opt-in needs a negotiated legacy session and declared events")
    func uninitializedAndEmptyServers() async throws {
        let server = SubscribeTestServer(store: MCPInMemoryEventSubscriptionStore(), allowsLegacyEvents: true)
        let session = Session(id: UUID())
        await session.setAccessToken("alice")
        for method in ["events/list", "events/subscribe", "events/unsubscribe"] {
            expectError(try await send(server, session: session, method: method), code: -32601)
        }
        let empty = try #require(try await initializeEventsSession(LegacyNoEventsServer(), session: session))
        #expect(empty["capabilities"]?["events"] == nil)
        #expect(empty["capabilities"]?["extensions"]?[MCPEventsExtension.identifier] == nil)
    }

    @Test("Authenticated session principals win over metadata, are digested, and cannot unsubscribe each other",
          arguments: [false, true])
    func authenticatedPrincipalsAndIsolation(userIdentity: Bool) async throws {
        let server = SubscribeTestServer(store: MCPInMemoryEventSubscriptionStore(), allowsLegacyEvents: true)
        let alice = Session(id: UUID())
        let bob = Session(id: UUID())
        for (session, name) in [(alice, "alice"), (bob, "bob")] {
            await session.setAccessToken(name)
            if userIdentity { await session.setUserInfo(UserInfo(sub: name)) }
            _ = try await initializeEventsSession(server, session: session)
        }
        var params = try subscribeParams()
        params["_meta"] = .object([
            MCPMetaKey.protocolVersion: .string("2026-07-28"), "accessToken": .string("bob")
        ])
        let subscribed = try result(try await send(server, session: alice, method: "events/subscribe", params: params))
            .decoded(EventsSubscribeResult.self)
        #expect(try await server.store.subscription(id: subscribed.id, now: Date())?.principal
                == SubscribeTestServer.eventPrincipalDigest("\(userIdentity ? "user" : "token"):alice"))
        var unsubscribe = try unsubscribeParams()
        unsubscribe["_meta"] = .object(["accessToken": .string("alice")])
        _ = try result(try await send(server, session: bob, method: "events/unsubscribe", params: unsubscribe))
        #expect(try await server.store.subscription(id: subscribed.id, now: Date()) != nil)
        unsubscribe["_meta"] = .object(["accessToken": .string("bob")])
        _ = try result(try await send(server, session: alice, method: "events/unsubscribe", params: unsubscribe))
        #expect(try await server.store.subscription(id: subscribed.id, now: Date()) == nil)
    }
}

private actor LegacyNoEventsServer: MCPServer, MCPEventProviding {
    nonisolated let allowsLegacyEvents = true
    var mcpEventMetadata: [MCPEventMetadata] { [] }
}
#endif
