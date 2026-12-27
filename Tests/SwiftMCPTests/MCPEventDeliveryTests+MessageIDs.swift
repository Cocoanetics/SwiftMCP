#if Server
import Foundation
import Testing
@testable import SwiftMCP

extension MCPEventDeliveryTests {
    @Test("One occurrence on two subscriptions has independent signed message IDs")
    func independentMessageIDs() async throws {
        let receiver = try LocalWebhookReceiver { _, _ in (200, [:]) }
        defer { receiver.stop() }
        let server = makeServer(target: receiver.target)
        let first = try #require(try await subscribe(server, url: Self.url + "/first"))
        let second = try #require(try await subscribe(server, url: Self.url + "/second"))
        #expect(first != second)

        let outcomes = try await emitBuild(server, eventId: "upstream_event")
        #expect(outcomes.count == 2)
        #expect(outcomes.allSatisfy { $0.status == .delivered && $0.eventId == "upstream_event" })
        let requests = receiver.requests
        #expect(requests.count == 2)
        #expect(Set(requests.compactMap { $0.headers["x-mcp-subscription-id"] }) == [first, second])
        #expect(Set(requests.compactMap { $0.headers["webhook-id"] }).count == 2)
        for request in requests {
            let messageId = try #require(request.headers["webhook-id"])
            #expect(messageId.hasPrefix("msg_"))
            #expect(messageId != "upstream_event")
            try WebhookSigner(secret: secret).verify(headers: request.headers, body: request.body)
            let occurrence = try JSONDecoder().decode(MCPEventOccurrence.self, from: request.body)
            #expect(occurrence.eventId == "upstream_event")
        }
    }
}
#endif
