#if Server
import Foundation
import Testing
@testable import SwiftMCP

private struct AdmissionHookTransport: MCPWebhookTransport {
    let prepare: @Sendable () async throws -> Void
    let posts: HTTPTransportBox<[[String: String]]>
    func admitted(url: URL, timeout: TimeInterval) async throws -> any MCPWebhookTransport {
        try await prepare()
        return self
    }
    func post(
        url: URL, headers: [String: String], body: Data, timeout: TimeInterval
    ) async throws -> MCPWebhookResponse {
        posts.modify { $0.append(headers) }
        return MCPWebhookResponse(statusCode: 200)
    }
}

@Suite("Delivery admission freshness", .tags(.unit))
struct WebhookDeliveryAdmissionTests {
    private func subscription() -> MCPEventSubscription {
        MCPEventSubscription(principal: "owner", name: "changed", arguments: .object([:]),
                             url: "https://example.test/hook", secret: WebhookSigner.generateSecret())
    }

    @Test("Revocation during admission prevents POST after admission completes")
    func revokeDuringAdmission() async throws {
        let store = MCPInMemoryEventSubscriptionStore()
        let record = subscription()
        _ = try await store.upsert(record, now: Date())
        let posts = HTTPTransportBox<[[String: String]]>([])
        let transport = AdmissionHookTransport(prepare: { _ = try await store.revoke(principal: record.principal) },
                                               posts: posts)
        let config = MCPEventDeliveryConfiguration(resolver: { _ in ["93.184.216.34"] }, transport: transport)
        let outcome = try await MCPEventDeliveryEngine.deliver(
            eventId: "event", body: Data(), to: record, store: store, configuration: config
        )
        #expect(outcome.attempts == 0)
        #expect(outcome.error == "subscription inactive")
        #expect(posts.value.isEmpty)
    }

    @Test("Secret, DNS validation and signing timestamp are refreshed after admission")
    func refreshAfterAdmission() async throws {
        let store = MCPInMemoryEventSubscriptionStore()
        let record = subscription()
        _ = try await store.upsert(record, now: Date())
        let posts = HTTPTransportBox<[[String: String]]>([])
        let admitted = HTTPTransportBox(false)
        let clock = HTTPTransportBox(Date())
        var refreshed = record
        refreshed.secret = WebhookSigner.generateSecret()
        let replacement = refreshed
        let transport = AdmissionHookTransport(prepare: {
            _ = try await store.upsert(replacement, now: Date())
            clock.value = clock.value.addingTimeInterval(600)
            admitted.value = true
        }, posts: posts)
        let config = MCPEventDeliveryConfiguration(resolver: { _ in
            #expect(admitted.value)
            return ["93.184.216.34"]
        }, transport: transport, now: { clock.value })
        let body = Data("{}".utf8)
        let outcome = try await MCPEventDeliveryEngine.deliver(
            eventId: "event", body: body, to: record, store: store, configuration: config
        )
        #expect(outcome.attempts == 1)
        let headers = try #require(posts.value.first)
        try WebhookSigner(secret: replacement.secret).verify(headers: headers, body: body, now: clock.value)
    }

    @Test("Local capacity exhaustion sends nothing and never disables a healthy subscription")
    func capacityIsLocal() async throws {
        let store = MCPInMemoryEventSubscriptionStore()
        let record = subscription()
        _ = try await store.upsert(record, now: Date())
        let posts = HTTPTransportBox<[[String: String]]>([])
        let transport = AdmissionHookTransport(prepare: {
            throw MCPWebhookAdmissionError.capacityUnavailable
        }, posts: posts)
        let config = MCPEventDeliveryConfiguration(resolver: { _ in ["93.184.216.34"] }, transport: transport)
        for _ in 0..<5 {
            let outcome = try await MCPEventDeliveryEngine.deliver(
                eventId: "event", body: Data(), to: record, store: store, configuration: config
            )
            #expect(outcome.attempts == 0)
            #expect(outcome.error == "local session capacity unavailable")
        }
        let current = try #require(try await store.subscription(id: record.id, now: Date()))
        #expect(current.isDeliveryActive)
        #expect(current.consecutiveDeliveryFailures == 0)
        #expect(current.lastDeliveryAt == nil)
        #expect(posts.value.isEmpty)
        let reason = await MCPEventDeliveryEngine.verifyCallback(
            url: record.url, secret: record.secret, subscriptionId: record.id, configuration: config
        )
        #expect(reason == .localCapacity)
    }
}
#endif
