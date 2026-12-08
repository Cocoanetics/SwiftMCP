#if Server
import Foundation
@testable import SwiftMCP

/// Answers every callback verification POST by echoing its challenge, and hands
/// delivery POSTs to `base` (or answers them 200), so tests about delivery get
/// past `events/subscribe` verification without a receiver that knows about it.
struct ChallengeEchoingTransport: MCPWebhookTransport {
    var base: (any MCPWebhookTransport)?
    let verifications = HTTPTransportBox(0)

    init(base: (any MCPWebhookTransport)? = nil) {
        self.base = base
    }

    func post(
        url: URL, headers: [String: String], body: Data, timeout: TimeInterval
    ) async throws -> MCPWebhookResponse {
        guard let base else { return MCPWebhookResponse(statusCode: 200) }
        return try await base.post(url: url, headers: headers, body: body, timeout: timeout)
    }

    func post(
        url: URL, headers: [String: String], body: Data, timeout: TimeInterval, maxResponseBytes: Int
    ) async throws -> MCPWebhookResponse {
        verifications.modify { $0 += 1 }
        let challenge = try JSONDecoder().decode(WebhookCallbackVerification.Challenge.self, from: body)
        return MCPWebhookResponse(
            statusCode: 200, body: try JSONEncoder().encode(["challenge": challenge.challenge])
        )
    }
}

extension MCPEventDeliveryConfiguration {
    /// Public-address resolution and challenge-echoing transport, for servers
    /// whose tests subscribe but never reach a real callback.
    static var verifyingForTests: MCPEventDeliveryConfiguration {
        MCPEventDeliveryConfiguration(resolver: { _ in ["93.184.216.34"] }, transport: ChallengeEchoingTransport())
    }
}

/// A real legacy handshake; subsequent requests need no per-request version metadata.
func initializeEventsSession(
    _ server: some MCPServer & Sendable,
    session: Session,
    version: String = "2025-11-25"
) async throws -> JSONValue? {
    await session.work { _ in
        let response = await server.handleMessage(.request(id: 1, method: "initialize", params: .object([
            "protocolVersion": .string(version),
            "capabilities": .object([:]),
            "clientInfo": .object(["name": .string("EventsTest"), "version": .string("1.0")])
        ])))
        _ = await server.handleMessage(.notification(method: "notifications/initialized"))
        guard case .response(let data) = response else { return nil }
        return data.result
    }
}
#endif
