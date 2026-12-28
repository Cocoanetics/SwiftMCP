#if Server
import Foundation
import Testing
@testable import SwiftMCP

/// One verification POST seen by ``ScriptedVerificationTransport``.
private struct VerificationRequest: Sendable {
    let url: URL
    let headers: [String: String]
    let body: Data
    let maxResponseBytes: Int
}

/// Answers verification POSTs with a scripted reply and records them.
private struct ScriptedVerificationTransport: MCPWebhookTransport {
    typealias Reply = @Sendable (WebhookCallbackVerification.Challenge) throws -> MCPWebhookResponse

    let reply: Reply
    /// How long each verification POST takes to answer.
    var delay: TimeInterval = 0
    let requests = HTTPTransportBox<[VerificationRequest]>([])

    func post(
        url: URL, headers: [String: String], body: Data, timeout: TimeInterval
    ) async throws -> MCPWebhookResponse {
        Issue.record("verification must read the response body")
        return MCPWebhookResponse(statusCode: 200)
    }

    func post(
        url: URL, headers: [String: String], body: Data, timeout: TimeInterval, maxResponseBytes: Int
    ) async throws -> MCPWebhookResponse {
        requests.modify {
            $0.append(VerificationRequest(url: url, headers: headers, body: body, maxResponseBytes: maxResponseBytes))
        }
        if delay > 0 { try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
        return try reply(try JSONDecoder().decode(WebhookCallbackVerification.Challenge.self, from: body))
    }
}

@Suite("MCPEvent: events/subscribe callback verification")
struct MCPEventCallbackVerificationTests {
    private static let url = "https://hooks.example.com/hook"
    private let secret = WebhookSigner.generateSecret()

    private static func jsonEcho(_ challenge: WebhookCallbackVerification.Challenge) throws -> MCPWebhookResponse {
        MCPWebhookResponse(statusCode: 200, body: try JSONEncoder().encode(["challenge": challenge.challenge]))
    }

    private func makeServer(
        legacy: Bool,
        transport: ScriptedVerificationTransport,
        resolver: @escaping WebhookURLPolicy.Resolver = { _ in ["93.184.216.34"] },
        cacheTTL: TimeInterval = 3600
    ) -> SubscribeTestServer {
        SubscribeTestServer(
            store: MCPInMemoryEventSubscriptionStore(),
            allowsLegacyEvents: legacy,
            configuration: MCPEventDeliveryConfiguration(
                resolver: resolver, transport: transport, verificationCacheTTL: cacheTTL
            )
        )
    }

    private func subscribe(
        _ server: SubscribeTestServer, token: String = "alice", project: String = "A", ttlMs: Int? = nil,
        now: Date? = nil
    ) async throws -> JSONRPCMessage {
        let handle: @Sendable (JSONRPCMessage) async -> JSONRPCMessage? = { message in
            if let now, case .request(let request) = message {
                return await server.handleEventsSubscribe(request, now: now)
            }
            return await server.handleMessage(message)
        }
        var params = try JSONDictionary(encoding: EventsSubscribeParams(
            name: "buildFinished",
            arguments: .object(["project": .string(project)]),
            delivery: EventsWebhookDelivery(url: Self.url, secret: secret),
            ttlMs: ttlMs
        ))
        if server.allowsLegacyEvents {
            let session = Session(id: UUID())
            await session.setAccessToken(token)
            _ = try await initializeEventsSession(server, session: session)
            let message = JSONRPCMessage.request(id: 2, method: "events/subscribe", params: .object(params))
            return try #require(await session.work { _ in await handle(message) })
        }
        params["_meta"] = .object([MCPMetaKey.protocolVersion: .string("2026-07-28"), "accessToken": .string(token)])
        let message = JSONRPCMessage.request(id: 1, method: "events/subscribe", params: .object(params))
        return try #require(await RequestContext(message: message).work { _ in await handle(message) })
    }

    private func subscriptionId(_ response: JSONRPCMessage) throws -> String? {
        guard case .response(let data) = response, let result = data.result else { return nil }
        return try result.decoded(EventsSubscribeResult.self).id
    }

    /// The `data.reason` of a `-32015` answer, or `nil` for anything else.
    private func callbackFailureReason(_ response: JSONRPCMessage) -> String? {
        guard case .errorResponse(let error) = response, error.error.code == -32015,
              case .object(let data)? = error.error.data, case .string(let reason)? = data["reason"] else {
            return nil
        }
        return reason
    }

    private func storedCount(_ server: SubscribeTestServer) async throws -> Int {
        try await server.store.subscriptions(principal: nil, now: Date()).count
    }

    @Test("An echoed challenge, as JSON or plain text, stores the subscription", arguments: [false, true])
    func validEcho(legacy: Bool) async throws {
        let replies: [(String, ScriptedVerificationTransport.Reply)] = [
            ("json", Self.jsonEcho),
            ("text", { MCPWebhookResponse(statusCode: 200, body: Data("\($0.challenge)\n".utf8)) })
        ]
        for (label, reply) in replies {
            let transport = ScriptedVerificationTransport(reply: reply)
            let server = makeServer(legacy: legacy, transport: transport)
            let id = try #require(try subscriptionId(try await subscribe(server)), "\(label)")
            #expect(transport.requests.value.count == 1, "\(label)")
            #expect(try await server.store.subscription(id: id, now: Date())?.isDeliveryActive == true, "\(label)")
        }
    }

    @Test("The verification POST is a signed challenge carrying the subscription id", arguments: [false, true])
    func signedChallenge(legacy: Bool) async throws {
        let transport = ScriptedVerificationTransport(reply: Self.jsonEcho)
        let server = makeServer(legacy: legacy, transport: transport)
        let id = try #require(try subscriptionId(try await subscribe(server)))

        let request = try #require(transport.requests.value.first)
        #expect(request.url.absoluteString == Self.url)
        #expect(request.maxResponseBytes > 0 && request.maxResponseBytes <= 4096)
        try WebhookSigner(secret: secret).verify(headers: request.headers, body: request.body)
        #expect(request.headers[MCPEventDeliveryEngine.subscriptionIdHeader] == id)
        #expect(request.headers["webhook-id"]?.isEmpty == false)
        let challenge = try JSONDecoder().decode(WebhookCallbackVerification.Challenge.self, from: request.body)
        #expect(challenge.type == "verification")
        #expect(challenge.challenge.count >= 32)

        let failure = await MCPEventDeliveryEngine.verifyCallback(
            url: Self.url, secret: secret, subscriptionId: id,
            configuration: server.eventDeliveryConfiguration
        )
        #expect(failure == nil)
        let next = try #require(transport.requests.value.last)
        let messageId = try #require(next.headers["webhook-id"])
        #expect(messageId.hasPrefix("msg_"))
        #expect(messageId != request.headers["webhook-id"])
        try WebhookSigner(secret: secret).verify(headers: next.headers, body: next.body)
    }

    @Test("A 200 without the echoed challenge is -32015 challenge_failed and stores nothing", arguments: [false, true])
    func missingEcho(legacy: Bool) async throws {
        let transport = ScriptedVerificationTransport { _ in MCPWebhookResponse(statusCode: 200) }
        let server = makeServer(legacy: legacy, transport: transport)
        let response = try await subscribe(server)
        #expect(callbackFailureReason(response) == "challenge_failed", "\(response)")
        #expect(try await storedCount(server) == 0)
    }

    @Test("A wrong challenge, a non-2xx status or a redirect is challenge_failed", arguments: [false, true])
    func rejectedReplies(legacy: Bool) async throws {
        let replies: [(String, ScriptedVerificationTransport.Reply)] = [
            ("wrong json", { _ in MCPWebhookResponse(statusCode: 200, body: Data(#"{"challenge":"nope"}"#.utf8)) }),
            ("wrong text", { _ in MCPWebhookResponse(statusCode: 200, body: Data("nope".utf8)) }),
            ("500 with echo", { MCPWebhookResponse(statusCode: 500, body: try Self.jsonEcho($0).body) }),
            ("404", { _ in MCPWebhookResponse(statusCode: 404) }),
            ("302 with echo", { MCPWebhookResponse(statusCode: 302, body: try Self.jsonEcho($0).body) })
        ]
        for (label, reply) in replies {
            let transport = ScriptedVerificationTransport(reply: reply)
            let server = makeServer(legacy: legacy, transport: transport)
            let response = try await subscribe(server)
            #expect(callbackFailureReason(response) == "challenge_failed", "\(label): \(response)")
            #expect(transport.requests.value.count == 1, "\(label): one attempt, no retry or redirect")
            #expect(try await storedCount(server) == 0, "\(label)")
        }
    }

    @Test("A timeout is reported as timeout, a transport error as unreachable", arguments: [false, true])
    func transportFailures(legacy: Bool) async throws {
        let cases: [(reason: String, error: any Error)] = [
            ("timeout", URLError(.timedOut)),
            ("unreachable", URLError(.cannotConnectToHost))
        ]
        for (reason, error) in cases {
            let transport = ScriptedVerificationTransport { _ in throw error }
            let server = makeServer(legacy: legacy, transport: transport)
            let response = try await subscribe(server)
            #expect(callbackFailureReason(response) == reason, "\(response)")
            #expect(try await storedCount(server) == 0, "\(reason)")
        }
    }

    @Test("A callback resolving to a private address is unreachable and never contacted", arguments: [false, true])
    func blockedAddress(legacy: Bool) async throws {
        let transport = ScriptedVerificationTransport(reply: Self.jsonEcho)
        let server = makeServer(legacy: legacy, transport: transport, resolver: { _ in ["10.0.0.5"] })
        let response = try await subscribe(server)
        #expect(callbackFailureReason(response) == "unreachable", "\(response)")
        #expect(transport.requests.value.isEmpty)
        #expect(try await storedCount(server) == 0)
    }

    @Test("A refresh of a verified (principal, URL) pair sends no second challenge", arguments: [false, true])
    func cacheHitOnRefresh(legacy: Bool) async throws {
        let transport = ScriptedVerificationTransport(reply: Self.jsonEcho)
        let server = makeServer(legacy: legacy, transport: transport)
        let first = try #require(try subscriptionId(try await subscribe(server)))
        let refreshed = try #require(try subscriptionId(try await subscribe(server)))
        #expect(first == refreshed)
        // Another filter on the same callback is covered by the same verification.
        _ = try #require(try subscriptionId(try await subscribe(server, project: "B")))
        #expect(transport.requests.value.count == 1)

        // Another principal proves control on its own.
        _ = try #require(try subscriptionId(try await subscribe(server, token: "bob")))
        #expect(transport.requests.value.count == 2)
    }

    @Test("Without caching, a refresh is challenged with the existing subscription's id", arguments: [false, true])
    func refreshUsesExistingId(legacy: Bool) async throws {
        let transport = ScriptedVerificationTransport(reply: Self.jsonEcho)
        let server = makeServer(legacy: legacy, transport: transport, cacheTTL: 0)
        let id = try #require(try subscriptionId(try await subscribe(server)))
        _ = try #require(try subscriptionId(try await subscribe(server)))
        let ids = transport.requests.value.map { $0.headers[MCPEventDeliveryEngine.subscriptionIdHeader] }
        #expect(ids == [id, id])
    }

    @Test("A record that lapses during verification is refreshed under the challenged id", arguments: [false, true])
    func lapseDuringVerificationKeepsId(legacy: Bool) async throws {
        var transport = ScriptedVerificationTransport(reply: Self.jsonEcho)
        transport.delay = 0.3
        let server = makeServer(legacy: legacy, transport: transport, cacheTTL: 0)
        let now = Date()
        let seeded = try await server.store.upsert(MCPEventSubscription(
            principal: SubscribeTestServer.eventPrincipalDigest("token:alice"), name: "buildFinished",
            arguments: .object(["project": .string("A")]), url: Self.url, secret: secret,
            createdAt: now, expiresAt: now.addingTimeInterval(0.1)
        ), now: now).subscription

        // Fix the lookup time so initialization and scheduling cannot expire the
        // seeded record before lookup. Verification still outlasts its lifetime.
        let id = try #require(try subscriptionId(try await subscribe(server, now: now)))
        #expect(id == seeded.id)
        let challenged = transport.requests.value.map { $0.headers[MCPEventDeliveryEngine.subscriptionIdHeader] }
        #expect(challenged == [seeded.id])
        #expect(try await server.store.subscription(id: id, now: Date())?.isDeliverable(at: Date()) == true)
    }

    @Test("A handshake slower than the requested TTL still grants the full lifetime", arguments: [false, true])
    func lifetimeStartsAfterVerification(legacy: Bool) async throws {
        var transport = ScriptedVerificationTransport(reply: Self.jsonEcho)
        transport.delay = 0.3
        let server = makeServer(legacy: legacy, transport: transport)
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let id = try #require(try subscriptionId(try await subscribe(server, ttlMs: 200, now: now)))
        // Inspect the grant against the request's clock: scheduling after the
        // response must not consume the short TTL before we can assert on it.
        let afterVerification = now.addingTimeInterval(transport.delay)
        let stored = try #require(try await server.store.subscription(id: id, now: afterVerification))
        #expect(stored.isDeliverable(at: afterVerification))
        #expect(stored.refreshedAt >= afterVerification)
        let expiresAt = try #require(stored.expiresAt)
        #expect(abs(expiresAt.timeIntervalSince(stored.refreshedAt) - 0.2) < 0.000001)
    }

    @Test("Overlapping first subscribes for one key challenge with the id that is stored", arguments: [false, true])
    func overlappingSubscribesShareId(legacy: Bool) async throws {
        var transport = ScriptedVerificationTransport(reply: Self.jsonEcho)
        transport.delay = 0.1
        let server = makeServer(legacy: legacy, transport: transport, cacheTTL: 0)
        async let first = subscribe(server)
        async let second = subscribe(server)
        let ids = [try subscriptionId(await first), try subscriptionId(await second)]
        let id = try #require(ids[0])
        #expect(ids[1] == id)
        let challenged = transport.requests.value.map { $0.headers[MCPEventDeliveryEngine.subscriptionIdHeader] }
        #expect(challenged == [id, id])
    }

    @Test("A failed verification is not cached", arguments: [false, true])
    func failureIsNotCached(legacy: Bool) async throws {
        let echo = HTTPTransportBox(false)
        let transport = ScriptedVerificationTransport { challenge in
            echo.value ? try Self.jsonEcho(challenge) : MCPWebhookResponse(statusCode: 200)
        }
        let server = makeServer(legacy: legacy, transport: transport)
        #expect(callbackFailureReason(try await subscribe(server)) == "challenge_failed")
        echo.value = true
        _ = try #require(try subscriptionId(try await subscribe(server)))
        #expect(transport.requests.value.count == 2)
    }

    @Test("The verification cache honors its TTL and entry limit")
    func cacheBounds() async {
        let cache = MCPCallbackVerificationCache()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        await cache.recordSuccess(principal: "p", url: "u1", now: start, ttl: 60, maxEntries: 2)
        #expect(await cache.isVerified(principal: "p", url: "u1", now: start.addingTimeInterval(59), ttl: 60))
        #expect(await !cache.isVerified(principal: "q", url: "u1", now: start, ttl: 60))
        #expect(await !cache.isVerified(principal: "p", url: "u1", now: start.addingTimeInterval(60), ttl: 60))

        await cache.recordSuccess(principal: "p", url: "a", now: start, ttl: 60, maxEntries: 2)
        await cache.recordSuccess(principal: "p", url: "b", now: start.addingTimeInterval(1), ttl: 60, maxEntries: 2)
        await cache.recordSuccess(principal: "p", url: "c", now: start.addingTimeInterval(2), ttl: 60, maxEntries: 2)
        let later = start.addingTimeInterval(3)
        #expect(await !cache.isVerified(principal: "p", url: "a", now: later, ttl: 60), "oldest evicted")
        #expect(await cache.isVerified(principal: "p", url: "b", now: later, ttl: 60))
        #expect(await cache.isVerified(principal: "p", url: "c", now: later, ttl: 60))
    }
}

@Suite("MCPEvent: URLSession transport verification reads")
struct URLSessionVerificationTransportTests {
    private func localURL(_ receiver: LocalWebhookReceiver) -> URL {
        URL(string: "http://127.0.0.1:\(receiver.port)\(receiver.path)")!
    }

    @Test("A verification POST reads the body up to the limit; a delivery POST reads none")
    func boundedBody() async throws {
        let receiver = try LocalWebhookReceiver(
            responseBody: { _ in Data(repeating: 0x61, count: 10_000) },
            handler: { _, _ in (200, [:]) }
        )
        defer { receiver.stop() }
        let transport = URLSessionWebhookTransport()
        let verification = try await transport.post(
            url: localURL(receiver), headers: [:], body: Data("{}".utf8), timeout: 5, maxResponseBytes: 64
        )
        #expect(verification.statusCode == 200)
        #expect(verification.body == Data(repeating: 0x61, count: 64))

        let delivery = try await transport.post(
            url: localURL(receiver), headers: [:], body: Data("{}".utf8), timeout: 5
        )
        #expect(delivery.statusCode == 200)
        #expect(delivery.body == nil)
    }

    @Test("A verification POST returns the echoed body intact")
    func echoedBody() async throws {
        let receiver = try LocalWebhookReceiver(
            responseBody: { request in
                let challenge = try? JSONDecoder().decode(
                    WebhookCallbackVerification.Challenge.self, from: request.body
                )
                return (try? JSONEncoder().encode(["challenge": challenge?.challenge ?? ""])) ?? Data()
            },
            handler: { _, _ in (200, [:]) }
        )
        defer { receiver.stop() }
        let challenge = WebhookCallbackVerification.Challenge()
        let response = try await URLSessionWebhookTransport().post(
            url: localURL(receiver), headers: [:], body: try challenge.body(), timeout: 5, maxResponseBytes: 4096
        )
        #expect(WebhookCallbackVerification.isValidResponse(
            statusCode: response.statusCode, body: response.body ?? Data(), for: challenge
        ))
    }

    @Test("A redirect answer to a verification POST is returned, not followed")
    func redirectRefused() async throws {
        let target = try LocalWebhookReceiver { _, _ in (200, [:]) }
        defer { target.stop() }
        let redirecting = try LocalWebhookReceiver { _, _ in
            (307, ["Location": "http://127.0.0.1:\(target.port)\(target.path)"])
        }
        defer { redirecting.stop() }
        let response = try await URLSessionWebhookTransport().post(
            url: localURL(redirecting), headers: [:], body: Data("{}".utf8), timeout: 5, maxResponseBytes: 4096
        )
        #expect(response.statusCode == 307)
        #expect(redirecting.requests.count == 1)
        #expect(target.requests.isEmpty)
    }
}
#endif
