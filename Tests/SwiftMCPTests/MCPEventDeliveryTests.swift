#if Server
import Foundation
import Testing
@testable import SwiftMCP

/// Sends through the real `URLSession` transport, but to the local receiver
/// instead of the (non-routable) callback host.
private struct LoopbackTransport: MCPWebhookTransport {
    let target: LoopbackTarget

    func post(
        url: URL, headers: [String: String], body: Data, timeout: TimeInterval
    ) async throws -> MCPWebhookResponse {
        let local = URL(string: "http://127.0.0.1:\(target.port)\(target.path)")!
        return try await URLSessionWebhookTransport().post(url: local, headers: headers, body: body, timeout: timeout)
    }
}

@MCPServer(name: "DeliveryTestServer", version: "1.0")
actor DeliveryTestServer {
    let store: any MCPEventSubscriptionStore
    let configuration: MCPEventDeliveryConfiguration

    init(store: any MCPEventSubscriptionStore, configuration: MCPEventDeliveryConfiguration) {
        self.store = store
        self.configuration = configuration
    }

    nonisolated var eventSubscriptionStore: any MCPEventSubscriptionStore { store }
    nonisolated var eventDeliveryConfiguration: MCPEventDeliveryConfiguration { configuration }

    /// A build finished.
    ///
    /// - Parameter project: Only builds of this project.
    @MCPEvent(delivery: ["webhook"])
    func buildFinished(project: String? = nil) -> String { "" }

    /// A free-form dictionary change.
    ///
    /// - Parameter count: Only changes with this count.
    @MCPEvent(delivery: ["webhook"])
    func changed(count: Int? = nil) -> [String: String] { [:] }
}

@Suite("MCPEvent: webhook delivery engine and emit")
struct MCPEventDeliveryTests {
    static let url = "https://hooks.example.com/hook"
    let secret = WebhookSigner.generateSecret()
    let publicResolver: WebhookURLPolicy.Resolver = { _ in ["93.184.216.34"] }

    func configuration(
        target: LoopbackTarget,
        resolver: WebhookURLPolicy.Resolver? = nil,
        delays: HTTPTransportBox<[TimeInterval]> = .init([]),
        maxAttempts: Int = 4,
        timeout: TimeInterval = 10,
        maxConcurrentDeliveries: Int = 16,
        disableAfterConsecutiveFailures: Int = 3
    ) -> MCPEventDeliveryConfiguration {
        MCPEventDeliveryConfiguration(
            resolver: resolver ?? publicResolver,
            transport: ChallengeEchoingTransport(base: LoopbackTransport(target: target)),
            maxAttempts: maxAttempts,
            initialBackoff: 1,
            timeout: timeout,
            maxConcurrentDeliveries: maxConcurrentDeliveries,
            disableAfterConsecutiveFailures: disableAfterConsecutiveFailures,
            jitter: { 1 },
            sleep: { delay in delays.modify { $0.append(delay) } }
        )
    }

    func makeServer(
        target: LoopbackTarget,
        resolver: WebhookURLPolicy.Resolver? = nil,
        delays: HTTPTransportBox<[TimeInterval]> = .init([])
    ) -> DeliveryTestServer {
        DeliveryTestServer(
            store: MCPInMemoryEventSubscriptionStore(),
            configuration: configuration(target: target, resolver: resolver, delays: delays)
        )
    }

    func subscribe(
        _ server: DeliveryTestServer, project: String = "A", token: String = "alice", unsubscribe: Bool = false,
        url: String = Self.url
    ) async throws -> String? {
        let arguments: JSONValue = .object(["project": .string(project)])
        let delivery = EventsWebhookDelivery(url: url, secret: unsubscribe ? nil : secret)
        let method = unsubscribe ? "events/unsubscribe" : "events/subscribe"
        let name = "buildFinished"
        var params = unsubscribe
            ? try JSONDictionary(
                encoding: EventsUnsubscribeParams(name: name, arguments: arguments, delivery: delivery)
            )
            : try JSONDictionary(
                encoding: EventsSubscribeParams(name: name, arguments: arguments, delivery: delivery)
            )
        params["_meta"] = .object([MCPMetaKey.protocolVersion: .string("2026-07-28"), "accessToken": .string(token)])
        let message = JSONRPCMessage.request(id: 1, method: method, params: .object(params))
        let response = try #require(await RequestContext(message: message).work { _ in
            await server.handleMessage(message)
        })
        guard case .response(let data) = response, let result = data.result else { return nil }
        return try? result.decoded(EventsSubscribeResult.self).id
    }

    func emitBuild(
        _ server: DeliveryTestServer, project: String = "A", eventId: String? = nil
    ) async throws -> [MCPEventDeliveryOutcome] {
        try await server.emit(
            "buildFinished", "ok", eventId: eventId, attributes: .object(["project": .string(project)])
        )
    }

    @Test("Subscribe, emit, verify signature and dedup id; after unsubscribe nothing is delivered")
    func endToEnd() async throws {
        let receiver = try LocalWebhookReceiver { _, _ in (200, [:]) }
        defer { receiver.stop() }
        let server = makeServer(target: receiver.target)

        let id = try #require(try await subscribe(server))
        _ = try await subscribe(server, project: "B")

        let outcomes = try await emitBuild(server, eventId: "evt_1")
        #expect(outcomes == [MCPEventDeliveryOutcome(
            subscriptionId: id, eventId: "evt_1", status: .delivered, attempts: 1, statusCode: 200
        )])

        let request = try #require(receiver.requests.first)
        #expect(receiver.requests.count == 1, "only the matching subscription receives it")
        try WebhookSigner(secret: secret).verify(headers: request.headers, body: request.body)
        let messageId = try #require(request.headers["webhook-id"])
        #expect(messageId.hasPrefix("msg_"))
        #expect(messageId != "evt_1")
        #expect(request.headers["x-mcp-subscription-id"] == id)
        let occurrence = try JSONDecoder().decode(MCPEventOccurrence.self, from: request.body)
        #expect(occurrence.eventId == "evt_1")
        #expect(occurrence.name == "buildFinished")
        #expect(occurrence.data == .object(["value": .string("ok")]))

        _ = try await subscribe(server, unsubscribe: true)
        #expect(try await emitBuild(server).isEmpty)
        #expect(receiver.requests.count == 1)
    }

    @Test("A flaky receiver is retried with backoff and Retry-After, keeping the webhook-id")
    func flakyReceiver() async throws {
        let receiver = try LocalWebhookReceiver { number, _ in
            number < 3 ? (503, number == 1 ? ["Retry-After": "5"] : [:]) : (200, [:])
        }
        defer { receiver.stop() }
        let delays = HTTPTransportBox<[TimeInterval]>([])
        let clock = HTTPTransportBox(Date())
        var config = configuration(target: receiver.target, delays: delays)
        config.now = { clock.value }
        config.sleep = { delay in
            delays.modify { $0.append(delay) }
            clock.modify { $0 = $0.addingTimeInterval(delay) }
        }
        let server = DeliveryTestServer(store: MCPInMemoryEventSubscriptionStore(), configuration: config)
        _ = try await subscribe(server)

        let outcome = try #require(try await emitBuild(server, eventId: "evt_retry").first)
        #expect(outcome.status == .delivered)
        #expect(outcome.attempts == 3)
        #expect(delays.value == [5, 2], "Retry-After outranks the 1 s backoff; the second wait is the doubled backoff")

        let requests = receiver.requests
        #expect(requests.count == 3)
        let messageId = try #require(requests.first?.headers["webhook-id"])
        #expect(messageId.hasPrefix("msg_"))
        #expect(messageId != "evt_retry")
        #expect(requests.allSatisfy { $0.headers["webhook-id"] == messageId })
        #expect(Set(requests.compactMap { $0.headers["webhook-timestamp"] }).count == 3)
        #expect(Set(requests.compactMap { $0.headers["webhook-signature"] }).count == 3)
        #expect(Set(requests.map(\.body)).count == 1, "the body is serialized once")
        for request in requests {
            try WebhookSigner(secret: secret).verify(headers: request.headers, body: request.body, now: clock.value)
            let occurrence = try JSONDecoder().decode(MCPEventOccurrence.self, from: request.body)
            #expect(occurrence.eventId == "evt_retry")
            #expect(occurrence.data == .object(["value": .string("ok")]))
        }
    }

    @Test("An offline receiver exhausts its attempts and reports failure")
    func offlineReceiver() async throws {
        let endpoint = try RefusingEndpoint()
        defer { endpoint.stop() }
        let delays = HTTPTransportBox<[TimeInterval]>([])
        let server = DeliveryTestServer(
            store: MCPInMemoryEventSubscriptionStore(),
            // Not every system refuses at once: macOS drops attempts at a port that is only bound, and
            // in CI on Windows this test ended as late as 50 seconds into the run. Webhook tests that
            // wait until no delivery is in flight wait for this one too (#457).
            configuration: configuration(target: endpoint.target, delays: delays, maxAttempts: 3, timeout: 1)
        )
        _ = try await subscribe(server)

        let outcome = try #require(try await emitBuild(server).first)
        #expect(outcome.status == .failed)
        #expect(outcome.attempts == 3)
        #expect(outcome.error != nil)
        #expect(delays.value.count == 2)
    }

    @Test("410, 413, other 4xx and redirects are not retried or followed")
    func permanentRejections() async throws {
        for status in [410, 413, 400, 302] {
            let receiver = try LocalWebhookReceiver { _, _ in
                (status, status == 302 ? ["Location": "http://127.0.0.1:1/elsewhere"] : [:])
            }
            defer { receiver.stop() }
            let server = makeServer(target: receiver.target)
            let id = try #require(try await subscribe(server))

            let outcome = try #require(try await emitBuild(server).first)
            #expect(outcome.status == .rejected, "\(status)")
            #expect(outcome.attempts == 1, "\(status)")
            #expect(outcome.statusCode == status)
            #expect(receiver.requests.count == 1, "\(status)")
            // The subscription itself survives a refused delivery.
            #expect(try await server.store.subscription(id: id, now: Date()) != nil, "\(status)")
        }
    }

    @Test("A callback that resolves to a private address is never contacted")
    func blockedAddress() async throws {
        let receiver = try LocalWebhookReceiver { _, _ in (200, [:]) }
        defer { receiver.stop() }
        let server = DeliveryTestServer(
            store: MCPInMemoryEventSubscriptionStore(),
            configuration: configuration(target: receiver.target, resolver: { _ in ["10.0.0.5"] })
        )
        // Verification refuses it at subscribe time; a record that resolved
        // publicly when stored is still re-vetted before every delivery.
        #expect(try await subscribe(server) == nil)
        _ = try await server.store.upsert(MCPEventSubscription(
            principal: DeliveryTestServer.eventPrincipalDigest("token:alice"), name: "buildFinished",
            arguments: .object(["project": .string("A")]), url: Self.url, secret: secret,
            expiresAt: Date().addingTimeInterval(600)
        ), now: Date())

        let outcome = try #require(try await emitBuild(server).first)
        #expect(outcome.status == .failed)
        #expect(outcome.attempts == 0)
        #expect(receiver.requests.isEmpty)
    }

    @Test("The system resolver returns numeric loopback addresses for localhost")
    func systemResolver() async throws {
        let addresses = try await WebhookURLPolicy.systemResolver("localhost")
        #expect(!addresses.isEmpty)
        #expect(addresses.allSatisfy { WebhookURLPolicy.isBlocked(address: $0) })
        #expect(addresses.contains { $0 == "127.0.0.1" || $0 == "::1" })
    }

    @Test("Retry-After accepts delay-seconds and HTTP-date forms")
    func retryAfterParsing() {
        let now = Date(timeIntervalSince1970: 1_000_000_000)
        #expect(URLSessionWebhookTransport.parseRetryAfter("7", now: now) == 7)
        #expect(URLSessionWebhookTransport.parseRetryAfter("Sun, 09 Sep 2001 01:46:50 GMT", now: now) == 10)
        #expect(URLSessionWebhookTransport.parseRetryAfter("Sun, 09 Sep 2001 01:46:30 GMT", now: now) == 0)
        #expect(URLSessionWebhookTransport.parseRetryAfter("soon", now: now) == nil)
    }

    @Test("The subscribe-time URL policy is the configured one")
    func configuredPolicyAtSubscribe() async throws {
        var config = configuration(target: .unused)
        config.urlPolicy = WebhookURLPolicy(allowedPorts: [8443])
        let server = DeliveryTestServer(store: MCPInMemoryEventSubscriptionStore(), configuration: config)
        #expect(try await subscribe(server) == nil, "the default URL uses port 443")
    }

    @Test("Many subscriptions are delivered with bounded concurrency")
    func boundedConcurrency() async throws {
        let receiver = try LocalWebhookReceiver { _, _ in (200, [:]) }
        defer { receiver.stop() }
        var config = configuration(target: receiver.target)
        config.maxConcurrentDeliveries = 2
        let server = DeliveryTestServer(store: MCPInMemoryEventSubscriptionStore(), configuration: config)
        for index in 0..<5 { _ = try await subscribe(server, token: "user\(index)") }
        let outcomes = try await emitBuild(server)
        #expect(outcomes.count == 5)
        #expect(outcomes.allSatisfy { $0.status == .delivered })
    }

    @Test("Unknown events and payloads that violate the schema are refused")
    func emitValidation() async throws {
        let server = makeServer(target: .unused)
        await #expect(throws: MCPEventEmitError.unknownEvent("nope")) { try await server.emit("nope", "x") }
        do {
            _ = try await server.emit("buildFinished", 42)
            Issue.record("a number is not a string payload")
        } catch let error as MCPEventEmitError {
            guard case .invalidPayload = error else {
                Issue.record("unexpected \(error)")
                return
            }
        }
    }
}
#endif
