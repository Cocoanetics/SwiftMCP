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

    @Test("Opted-in initialized legacy sessions advertise, list, subscribe, refresh and unsubscribe")
    func legacyInitializedWebhookLifecycle() async throws {
        let transport = ChallengeEchoingTransport()
        let store = MCPInMemoryEventSubscriptionStore()
        let server = SubscribeTestServer(
            store: store, allowsLegacyEvents: true,
            configuration: MCPEventDeliveryConfiguration(resolver: { _ in ["93.184.216.34"] }, transport: transport)
        )
        let session = Session(id: UUID())
        await session.setAccessToken("alice")
        let initialized = try #require(try await initializeEventsSession(server, session: session))
        #expect(initialized["protocolVersion"] == .string("2025-11-25"))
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
        let server = SubscribeTestServer(store: MCPInMemoryEventSubscriptionStore(), allowsLegacyEvents: true)
        let session = Session(id: UUID())
        _ = try await initializeEventsSession(server, session: session)
        await session.work { _ in
            #expect(await MCPTaskPrincipal.current().rawValue == "session:\(session.id.uuidString)")
            #expect(await !server.eventsCallerIsAuthenticated())
        }
        for (method, params) in [
            ("events/subscribe", try subscribeParams()), ("events/unsubscribe", try unsubscribeParams())
        ] {
            let response = try await send(server, session: session, method: method, params: params)
            guard case .errorResponse(let error) = response else {
                Issue.record("expected authentication rejection, got \(response)")
                continue
            }
            #expect(error.error.code == -32600)
        }
        #expect(try await server.store.subscriptions(principal: nil, now: Date()).isEmpty)
    }
}
#endif
